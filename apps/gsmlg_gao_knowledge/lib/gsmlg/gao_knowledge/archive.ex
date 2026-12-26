defmodule GSMLG.GaoKnowledge.Archive do
  @moduledoc """
  Byte-preserving imports and exports for a quiesced OKF bundle.

  ZIP operations work with exact `{path, bytes}` entries in memory. Directory
  operations require an existing root and a quiesced, trusted local filesystem
  tree. Import plans identify collisions before writes. A storage caller still
  needs to use a create-only write at its own commit boundary.
  """

  alias GSMLG.GaoKnowledge.Okf.Zip
  alias GSMLG.GaoKnowledge.Path, as: BundlePath

  @incompatible ~r/[\x00-\x1f\x7f<>:"|?*]/
  @device_name ~r/\A(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(?:\.|\z)/iu

  @doc "Encodes exact visible entries into a ZIP without a private manifest."
  def encode(entries) do
    with {:ok, files, _namespace} <- validate_files(entries) do
      Zip.encode(files)
    end
  end

  @doc """
  Reads a single-volume ZIP with UTF-8 member names and stored or deflated
  files. Limits are 128 MiB each for compressed and expanded bytes and 20,000 entries.
  """
  def decode(archive) do
    with {:ok, members, offset} <- Zip.list(archive),
         {:ok, checked, _namespace} <- validate_members(members) do
      checked
      |> Enum.reduce_while({:ok, []}, fn
        %{type: :directory}, acc ->
          {:cont, acc}

        member, {:ok, files} ->
          case Zip.read_member(archive, member, offset) do
            {:ok, bytes} -> {:cont, {:ok, [{member.path, bytes} | files]}}
            {:error, _} = error -> {:halt, error}
          end
      end)
      |> ordered_files()
    end
  end

  @doc "Builds a create-only import plan from bundle entries and known target keys."
  def plan_import(entries, existing_paths) do
    with {:ok, files, _namespace} <- validate_files(entries),
         {:ok, namespace} <- index_existing(Enum.map(existing_paths, &{&1, :regular})) do
      {:ok, plan(files, namespace)}
    end
  end

  @doc "Checks file names against the same portable namespace used for export."
  def validate_paths(paths) do
    with {:ok, _namespace} <- index_existing(Enum.map(paths, &{&1, :regular})), do: :ok
  end

  @doc "Reports planned file conflicts against a known inventory without reading file bytes."
  def preflight_paths(paths, existing_paths) do
    with {:ok, %{conflicts: conflicts}} <-
           plan_import(Enum.map(paths, &{&1, ""}), existing_paths) do
      {:ok, conflicts}
    end
  end

  @doc "Builds a predicate for existing files that cannot coexist with the incoming paths."
  def displacement_filter(paths) do
    with {:ok, namespace} <- index_existing(Enum.map(paths, &{&1, :regular})) do
      {:ok,
       fn path ->
         match?({:error, [%{code: :filesystem_collision}]}, add_entry(path, :regular, namespace))
       end}
    end
  end

  @doc "Reads exact visible bytes from a quiesced directory tree."
  def read_directory(root) do
    with {:ok, root, nodes} <- existing_tree(root),
         {:ok, _namespace} <- index_existing(nodes) do
      nodes
      |> Enum.reduce_while({:ok, []}, fn
        {path, :regular}, {:ok, files} ->
          case File.read(Path.join(root, path)) do
            {:ok, bytes} -> {:cont, {:ok, [{path, bytes} | files]}}
            {:error, reason} -> {:halt, error(:filesystem_error, path, reason)}
          end

        _, acc ->
          {:cont, acc}
      end)
      |> ordered_files()
    end
  end

  @doc "Writes only new regular files to an existing quiesced directory tree."
  def write_directory(root, entries) do
    with {:ok, files, _namespace} <- validate_files(entries),
         {:ok, root, nodes} <- existing_tree(root),
         {:ok, namespace} <- index_existing(nodes) do
      %{entries: create, conflicts: conflicts} = plan(files, namespace)
      {written, failed} = Enum.reduce(create, {[], []}, &write_entry(root, &1, &2))
      {:ok, %{written: Enum.reverse(written), conflicts: conflicts ++ Enum.reverse(failed)}}
    end
  end

  defp validate_files(entries) do
    entries
    |> Enum.reduce_while({:ok, [], %{}}, fn
      {path, bytes}, {:ok, files, namespace} when is_binary(path) and is_binary(bytes) ->
        case add_entry(path, :regular, namespace) do
          :excluded -> {:cont, {:ok, files, namespace}}
          {:ok, namespace} -> {:cont, {:ok, [{path, bytes} | files], namespace}}
          {:error, _} = error -> {:halt, error}
        end

      _, _ ->
        {:halt, error(:invalid_entry)}
    end)
    |> case do
      {:ok, files, namespace} -> {:ok, Enum.sort(files), namespace}
      error -> error
    end
  end

  defp validate_members(members) do
    Enum.reduce_while(members, {:ok, [], %{}}, fn member, {:ok, checked, namespace} ->
      path =
        if member.type == :directory do
          binary_part(member.name, 0, byte_size(member.name) - 1)
        else
          member.name
        end

      case add_entry(path, member.type, namespace) do
        :excluded -> {:cont, {:ok, checked, namespace}}
        {:ok, namespace} -> {:cont, {:ok, [Map.put(member, :path, path) | checked], namespace}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp index_existing(nodes) do
    Enum.reduce_while(nodes, {:ok, %{}}, fn {path, type}, {:ok, namespace} ->
      case add_entry(path, type, namespace) do
        :excluded -> {:cont, {:ok, namespace}}
        {:ok, namespace} -> {:cont, {:ok, namespace}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp add_entry(path, type, namespace) do
    case portable_path(path) do
      {:ok, segments} ->
        case insert_path(segments, type, namespace, "", "") do
          {:error, [error]} -> {:error, [%{error | path: path}]}
          result -> result
        end

      :excluded ->
        :excluded

      {:error, _} = error ->
        error
    end
  end

  defp portable_path(path) do
    with {:ok, ^path} <- BundlePath.validate(path) do
      segments = BundlePath.segments(path)

      cond do
        BundlePath.excluded?(path) ->
          :excluded

        Enum.any?(segments, &incompatible_segment?/1) ->
          error(:incompatible_filesystem_path, path)

        true ->
          {:ok, segments}
      end
    else
      _ -> error(:unsupported_path, path)
    end
  end

  defp incompatible_segment?(part) do
    byte_size(part) > 255 or Regex.match?(@incompatible, part) or Regex.match?(@device_name, part) or
      String.ends_with?(part, [" ", "."])
  end

  defp insert_path([part], type, namespace, exact_prefix, folded_prefix) do
    insert_node(namespace, exact_prefix <> part, folded_prefix <> folded(part), type)
  end

  defp insert_path([part | rest], type, namespace, exact_prefix, folded_prefix) do
    exact = exact_prefix <> part
    folded = folded_prefix <> folded(part)

    with {:ok, namespace} <- insert_node(namespace, exact, folded, :directory) do
      insert_path(rest, type, namespace, exact <> "/", folded <> "/")
    end
  end

  defp insert_node(namespace, path, folded, type) do
    case Map.fetch(namespace, folded) do
      :error -> {:ok, Map.put(namespace, folded, {path, type})}
      {:ok, {^path, :directory}} when type == :directory -> {:ok, namespace}
      {:ok, {^path, :regular}} when type == :regular -> error(:duplicate_path, path)
      {:ok, {other, _}} -> error(:filesystem_collision, path, other)
    end
  end

  defp folded(part), do: part |> :string.casefold() |> String.normalize(:nfc)

  defp plan(files, target) do
    {entries, conflicts} =
      Enum.reduce(files, {[], []}, fn {path, _bytes} = file, {entries, conflicts} ->
        case add_entry(path, :regular, target) do
          {:ok, _} ->
            {[file | entries], conflicts}

          {:error, [%{code: :duplicate_path}]} ->
            {entries, [%{path: path, code: :already_exists} | conflicts]}

          {:error, [error]} ->
            {entries, [error | conflicts]}
        end
      end)

    %{entries: Enum.reverse(entries), conflicts: Enum.reverse(conflicts)}
  end

  defp existing_tree(root) do
    absolute = Path.expand(root)

    with :ok <- check_root(absolute),
         {:ok, nodes} <- walk(absolute, "", []) do
      {:ok, absolute, nodes}
    end
  end

  defp check_root(root) do
    root
    |> Path.split()
    |> Enum.reduce_while({:ok, nil}, fn part, {:ok, prefix} ->
      path = if prefix, do: Path.join(prefix, part), else: part

      case File.lstat(path) do
        {:ok, %{type: :directory}} -> {:cont, {:ok, path}}
        {:ok, _} -> {:halt, error(:unsupported_file_type, path)}
        {:error, reason} -> {:halt, error(:filesystem_error, path, reason)}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp walk(root, relative, nodes) do
    case File.ls(Path.join(root, relative)) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.reduce_while({:ok, nodes}, fn name, {:ok, nodes} ->
          path = if relative == "", do: name, else: relative <> "/" <> name

          case inspect_node(root, path, nodes) do
            {:ok, nodes} -> {:cont, {:ok, nodes}}
            {:error, _} = error -> {:halt, error}
          end
        end)

      {:error, reason} ->
        error(:filesystem_error, relative, reason)
    end
  end

  defp inspect_node(root, relative, nodes) do
    case portable_path(relative) do
      :excluded -> {:ok, nodes}
      {:ok, _} -> walk_node(root, relative, nodes)
      {:error, _} = error -> error
    end
  end

  defp walk_node(root, relative, nodes) do
    case File.lstat(Path.join(root, relative)) do
      {:ok, %{type: :regular}} -> {:ok, [{relative, :regular} | nodes]}
      {:ok, %{type: :directory}} -> walk(root, relative, [{relative, :directory} | nodes])
      {:ok, _} -> error(:unsupported_file_type, relative)
      {:error, reason} -> error(:filesystem_error, relative, reason)
    end
  end

  defp write_entry(root, {path, bytes}, {written, failed}) do
    file = Path.join(root, path)
    directories = path |> BundlePath.segments() |> Enum.drop(-1)

    with :ok <- check_root(root),
         :ok <- ensure_directories(root, directories),
         :ok <- publish_new(file, bytes) do
      {[path | written], failed}
    else
      {:error, :eexist} ->
        {written, [%{path: path, code: :already_exists} | failed]}

      {:error, [error]} ->
        {written, [error | failed]}

      {:error, reason} ->
        {written, [%{path: path, code: :filesystem_error, reason: reason} | failed]}
    end
  end

  defp ensure_directories(_, []), do: :ok

  defp ensure_directories(prefix, [directory | rest]) do
    path = Path.join(prefix, directory)

    with :ok <- create_directory(path),
         {:ok, %{type: :directory}} <- File.lstat(path) do
      ensure_directories(path, rest)
    else
      {:ok, _} -> error(:unsupported_file_type, path)
      {:error, _} = error -> error
    end
  end

  defp create_directory(path) do
    case File.mkdir(path) do
      {:error, :eexist} -> :ok
      result -> result
    end
  end

  defp publish_new(file, bytes) do
    stage =
      Path.join(
        Path.dirname(file),
        ".gao-knowledge-#{Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)}"
      )

    File.open(stage, [:write, :binary, :exclusive], fn handle -> IO.binwrite(handle, bytes) end)
    |> case do
      {:ok, result} ->
        try do
          with :ok <- result, do: File.ln(stage, file)
        after
          File.rm(stage)
        end

      error ->
        error
    end
  end

  defp ordered_files({:ok, files}), do: {:ok, Enum.sort(files)}
  defp ordered_files(error), do: error

  defp error(code, path \\ nil, reason \\ nil),
    do: {:error, [%{code: code, path: path, reason: reason}]}
end
