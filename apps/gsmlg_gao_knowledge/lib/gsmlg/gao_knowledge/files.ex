defmodule GSMLG.GaoKnowledge.Files do
  @moduledoc "Administrative S3-backed file operations and quiesced bundle transfer."

  alias GSMLG.GaoKnowledge.{Archive, Bundle, DirectoryIndex, Token}
  alias GSMLG.GaoKnowledge.Path, as: KnowledgePath
  alias GSMLG.Storage.{EmbeddedESS, UploadSource}

  @download_limit 33_554_432
  @archive_limit 134_217_728
  @archive_file_limit 20_000

  def list(bundle_id, directory \\ "", cursor \\ nil) do
    with {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, prefix} <- directory_prefix(bundle, directory),
         {:ok, offset, generation} <- page_offset(bundle, prefix, cursor),
         {:ok, %{bucket_generation: ^generation} = page} <-
           EmbeddedESS.list_objects_page(bundle.backend, prefix, offset, 200),
         {:ok, cursor} <- next_cursor(bundle, prefix, generation, page.next_cursor) do
      {files, directories} = directory_entries(bundle, prefix, page.objects)
      files = files |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      directories = directories |> Enum.uniq() |> Enum.sort()
      {:ok, %{files: files, directories: directories, next_cursor: cursor}}
    else
      {:ok, _unexpected_page} -> {:error, :directory_changed}
      {:error, _} = error -> error
    end
  end

  @doc """
  Counts and pages a directory's direct visible children, directories first.

  Each implicit directory occupies one item regardless of descendant count.
  Names retain the existing case-sensitive ordering and hidden-only directories
  stay excluded. Page numbers are clamped; page sizes are 10, 25, 50, 100 or 200.
  Set `:kind` to `:directories` or `:files` to count and page only that kind.
  The default `:all` includes both. All kinds share the same listing cache.
  File details are included only for the returned files.
  Concurrent bucket mutations invalidate the complete inventory.
  """
  def directory_page(bundle_id, directory \\ "", options \\ []) do
    with {:ok, requested_page, page_size, kind} <- pagination(options),
         {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, prefix} <- directory_prefix(bundle, directory),
         {:ok, {generation, _revision} = revision} <-
           EmbeddedESS.listing_revision(bundle.backend),
         index = {bundle.backend.backend_id, prefix, revision},
         {:ok, page} <-
           DirectoryIndex.page(index, requested_page, page_size, kind, fn ->
             directory_inventory(bundle, prefix, generation, nil, %{}, MapSet.new())
           end),
         {:ok, ^revision} <- EmbeddedESS.listing_revision(bundle.backend) do
      {:ok, Map.put(page, :snapshot, snapshot(bundle, revision))}
    else
      {:ok, _changed_revision} -> {:error, :directory_changed}
      {:error, _} = error -> error
    end
  end

  def snapshot(bundle, revision), do: Bundle.identity({bundle.backend.backend_id, revision})

  def download_head(bundle_id, path) do
    with {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, key} <- Bundle.key(bundle, path),
         {:ok, head} <- EmbeddedESS.head(bundle.backend, key) do
      {:ok, bundle.backend, head}
    end
  end

  def download(bundle_id, path) do
    with {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, key} <- Bundle.key(bundle, path) do
      EmbeddedESS.read(bundle.backend, key, nil, @download_limit)
    end
  end

  def upload(bundle_id, path, bytes, content_type)
      when is_binary(bytes) and byte_size(bytes) <= @download_limit and is_binary(content_type) do
    with {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, key} <- Bundle.key(bundle, path),
         {:ok, generation} <- EmbeddedESS.generation(bundle.backend) do
      create(bundle.backend, generation, key, bytes, content_type)
    end
  end

  def upload(_bundle, _path, _bytes, _mime), do: {:error, :limit_exceeded}

  @doc "Streams a server-owned temporary file into a create-only ESS operation."
  def upload_file(bundle_id, path, local_path, content_type)
      when is_binary(local_path) and is_binary(content_type) do
    with {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, key} <- Bundle.key(bundle, path),
         {:ok, generation} <- EmbeddedESS.generation(bundle.backend) do
      result =
        UploadSource.with_file(local_path, path, @download_limit, fn source ->
          # ESS consumes the enumerable during commit, before the descriptor closes.
          chunks = Stream.flat_map(source.parts, &UploadSource.stream(source, &1))
          create(bundle.backend, generation, key, chunks, content_type)
        end)

      reader_error = Exception.message(%UploadSource.ReadError{})

      case result do
        {:error, {:file_too_large, _, _}} -> {:error, :limit_exceeded}
        # LocalCAS converts enumerable exceptions to stage errors with a message.
        {:error, {:stage, ^reader_error}} -> {:error, :upload_integrity_failed}
        other -> other
      end
    end
  rescue
    UploadSource.ReadError -> {:error, :upload_integrity_failed}
  end

  def upload_file(_bundle, _path, _local_path, _mime), do: {:error, :invalid_input}

  @doc "Creates a new implicit directory with an empty, create-only OKF index."
  def create_directory(id, snapshot, path) do
    with {:ok, bundle} <- Bundle.capture(id),
         {:ok, key} <- Bundle.key(bundle, path),
         {:ok, index} <- Bundle.key(bundle, path <> "/index.md"),
         {:ok, {generation, _} = revision} <- EmbeddedESS.listing_revision(bundle.backend),
         true <- snapshot(bundle, revision) == snapshot,
         {:ok, %{keys: []}} <- EmbeddedESS.list_page(bundle.backend, key <> "/", nil, 1),
         {:ok, ^revision} <- EmbeddedESS.listing_revision(bundle.backend) do
      create(bundle.backend, generation, index, "", "text/markdown")
    else
      {:ok, %{keys: [_ | _]}} -> {:error, :destination_exists}
      {:error, _} = error -> error
      _ -> {:error, :directory_changed}
    end
  end

  def copy(bundle_id, source, target) do
    with {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, source_key} <- Bundle.key(bundle, source),
         {:ok, target_key} <- Bundle.key(bundle, target),
         {:ok, source} <- EmbeddedESS.head(bundle.backend, source_key) do
      EmbeddedESS.copy(bundle.backend, source, target_key)
    end
  end

  def delete(bundle_id, path) do
    with {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, key} <- Bundle.key(bundle, path),
         {:ok, source} <- EmbeddedESS.head(bundle.backend, key) do
      EmbeddedESS.delete(bundle.backend, source)
    end
  end

  def export_quiesced(bundle_id) do
    with {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, generation} <- EmbeddedESS.generation(bundle.backend),
         {:ok, paths} <- inventory(bundle, generation, nil, [], @archive_file_limit),
         {:ok, entries} <- read_entries(bundle, generation, paths),
         {:ok, ^generation} <- EmbeddedESS.generation(bundle.backend) do
      Archive.encode(entries)
    else
      {:ok, _} -> {:error, :generation_changed}
      {:error, _} = error -> error
    end
  end

  def import_quiesced(bundle_id, archive) do
    with {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, generation} <- EmbeddedESS.generation(bundle.backend),
         {:ok, entries} <- Archive.decode(archive),
         {:ok, inventory} <- inventory(bundle, generation, nil, [], @archive_file_limit),
         {:ok, plan} <- Archive.plan_import(entries, inventory) do
      {written, rejected} =
        Enum.reduce(plan.entries, {[], []}, &import_entry(bundle, generation, &1, &2))

      {:ok,
       %{
         written: Enum.reverse(written),
         conflicts: plan.conflicts,
         rejected: Enum.reverse(rejected)
       }}
    end
  end

  defp import_entry(bundle, generation, {path, bytes}, {written, rejected}) do
    result =
      with {:ok, key} <- Bundle.key(bundle, path) do
        create(bundle.backend, generation, key, bytes, media_type(path))
      end

    case result do
      {:ok, _} -> {[path | written], rejected}
      {:error, reason} -> {written, [%{path: path, reason: reason} | rejected]}
    end
  end

  defp directory_prefix(bundle, ""), do: {:ok, bundle.prefix}

  defp directory_prefix(bundle, directory) do
    with {:ok, prefix} <- Bundle.key(bundle, directory), do: {:ok, prefix <> "/"}
  end

  defp pagination(options) when is_list(options) do
    if Keyword.keyword?(options) do
      page = Keyword.get(options, :page, 1)
      page_size = Keyword.get(options, :page_size, 50)
      kind = Keyword.get(options, :kind, :all)

      if is_integer(page) and page >= 1 and page_size in [10, 25, 50, 100, 200] and
           kind in [:all, :directories, :files],
         do: {:ok, page, page_size, kind},
         else: {:error, :invalid_pagination}
    else
      {:error, :invalid_pagination}
    end
  end

  defp pagination(_options), do: {:error, :invalid_pagination}

  defp directory_inventory(bundle, prefix, generation, cursor, files, directories) do
    with {:ok, %{bucket_generation: ^generation} = page} <-
           EmbeddedESS.list_objects_page(bundle.backend, prefix, cursor, 1_000) do
      {page_files, page_directories} = directory_entries(bundle, prefix, page.objects)

      files =
        Enum.reduce(page_files, files, fn {path, metadata}, inventory ->
          details = %{
            size: file_size(metadata[:size]),
            modified_at: file_modified_at(metadata[:updated_at] || metadata[:created_at])
          }

          Map.put(inventory, path, details)
        end)

      directories = Enum.reduce(page_directories, directories, &MapSet.put(&2, &1))

      if page.next_cursor do
        directory_inventory(bundle, prefix, generation, page.next_cursor, files, directories)
      else
        {:ok, files, Enum.sort(directories)}
      end
    else
      {:ok, _changed_generation} -> {:error, :directory_changed}
      {:error, _} = error -> error
    end
  end

  defp file_size(size) when is_integer(size) and size >= 0, do: size
  defp file_size(_size), do: nil

  defp file_modified_at(%DateTime{} = modified_at), do: modified_at

  defp file_modified_at(timestamp) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, modified_at, _offset} -> modified_at
      {:error, _reason} -> nil
    end
  end

  defp file_modified_at(_timestamp), do: nil

  defp page_offset(bundle, _prefix, nil) do
    with {:ok, generation} <- EmbeddedESS.generation(bundle.backend), do: {:ok, nil, generation}
  end

  defp page_offset(bundle, prefix, cursor) do
    with {:ok, {id, cursor_backend, ^prefix, cursor_generation, offset}} <-
           Token.verify(:directory, cursor),
         true <- id == bundle.id and cursor_backend == bundle.backend.backend_id,
         {:ok, ^cursor_generation} <- EmbeddedESS.generation(bundle.backend) do
      {:ok, offset, cursor_generation}
    else
      _ -> {:error, :directory_changed}
    end
  end

  defp next_cursor(_bundle, _prefix, _generation, nil), do: {:ok, nil}

  defp next_cursor(bundle, prefix, generation, offset) do
    Token.sign(:directory, {bundle.id, bundle.backend.backend_id, prefix, generation, offset})
  end

  defp directory_entries(bundle, prefix, objects) do
    prefix_size = byte_size(prefix)

    Enum.reduce(objects, {[], []}, fn
      {<<^prefix::binary-size(prefix_size), suffix::binary>> = key, metadata},
      {files, dirs} = acc ->
        classify_entry(
          bundle,
          key,
          fn path ->
            case :binary.split(suffix, "/") do
              [_name] ->
                {[{path, metadata} | files], dirs}

              [name, _rest] ->
                classify_entry(bundle, prefix <> name, &{files, [&1 | dirs]}, {files, dirs})
            end
          end,
          acc
        )

      _, acc ->
        acc
    end)
  end

  defp classify_entry(bundle, key, fun, acc) do
    with {:ok, path} <- Bundle.relative_path(bundle, key),
         {:ok, ^path} <- KnowledgePath.validate(path),
         false <- KnowledgePath.excluded?(path) do
      fun.(path)
    else
      _ -> acc
    end
  end

  @doc "Enumerates visible paths without the ZIP file count or size limits."
  def inventory(bundle, generation), do: inventory(bundle, generation, nil, [], :unbounded)

  defp inventory(bundle, generation, cursor, acc, remaining) do
    with {:ok, %{bucket_generation: ^generation} = page} <-
           EmbeddedESS.list_page(bundle.backend, bundle.prefix, cursor),
         {:ok, paths} <- visible_paths(bundle, page.keys),
         true <- remaining == :unbounded or length(paths) <= remaining do
      if page.next_cursor do
        left = if remaining == :unbounded, do: :unbounded, else: remaining - length(paths)
        inventory(bundle, generation, page.next_cursor, [paths | acc], left)
      else
        {:ok, Enum.reverse([paths | acc]) |> List.flatten()}
      end
    else
      false -> {:error, :limit_exceeded}
      {:ok, _} -> {:error, :generation_changed}
      {:error, _} = error -> error
    end
  end

  defp visible_paths(bundle, keys) do
    Enum.reduce_while(keys, {:ok, []}, fn key, {:ok, acc} ->
      with {:ok, path} <- Bundle.relative_path(bundle, key),
           false <- KnowledgePath.excluded?(path),
           {:ok, ^path} <- KnowledgePath.validate(path) do
        {:cont, {:ok, [path | acc]}}
      else
        true -> {:cont, {:ok, acc}}
        {:error, _} -> {:halt, {:error, {:unsupported_path, key}}}
      end
    end)
  end

  defp read_entries(bundle, generation, paths) do
    Enum.reduce_while(paths, {:ok, [], @archive_limit}, fn path, {:ok, entries, remaining} ->
      with {:ok, key} <- Bundle.key(bundle, path),
           {:ok, %{bucket_generation: ^generation, bytes: bytes}} <-
             EmbeddedESS.read(bundle.backend, key, nil, remaining) do
        {:cont, {:ok, [{path, bytes} | entries], remaining - byte_size(bytes)}}
      else
        {:ok, _} -> {:halt, {:error, :generation_changed}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries, _} -> {:ok, entries}
      error -> error
    end
  end

  defp create(backend, generation, key, bytes, mime) do
    operation =
      EmbeddedESS.prepare_create(backend, generation, key, bytes, mime, Ecto.UUID.generate())

    EmbeddedESS.commit(backend, operation)
  end

  defp media_type(path), do: MIME.from_path(path)
end
