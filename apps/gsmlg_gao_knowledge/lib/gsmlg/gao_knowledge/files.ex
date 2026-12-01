defmodule GSMLG.GaoKnowledge.Files do
  @moduledoc "Administrative S3-backed file operations and quiesced bundle transfer."

  alias GSMLG.GaoKnowledge.{Archive, Bundle, Token}
  alias GSMLG.GaoKnowledge.Migration.Journal
  alias GSMLG.GaoKnowledge.Path, as: KnowledgePath
  alias GSMLG.Repo
  alias GSMLG.Storage.EmbeddedESS

  @download_limit 33_554_432
  @archive_limit 134_217_728
  @archive_file_limit 20_000

  def list(bundle_id, directory \\ "", cursor \\ nil) do
    with {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, prefix} <- directory_prefix(bundle, directory),
         {:ok, offset, generation} <- page_offset(bundle, prefix, cursor),
         {:ok, %{bucket_generation: ^generation} = page} <-
           EmbeddedESS.list_page(bundle.backend, prefix, offset, 200),
         {:ok, cursor} <- next_cursor(bundle, prefix, generation, page.next_cursor) do
      {files, directories} = directory_entries(bundle, prefix, page.keys)
      {:ok, %{files: files, directories: directories, next_cursor: cursor}}
    else
      {:ok, _unexpected_page} -> {:error, :directory_changed}
      {:error, _} = error -> error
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
    with :ok <- writable(bundle_id),
         {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, key} <- Bundle.key(bundle, path),
         {:ok, generation} <- EmbeddedESS.generation(bundle.backend) do
      with_write(bundle.id, fn -> create(bundle.backend, generation, key, bytes, content_type) end)
    end
  end

  def upload(_bundle, _path, _bytes, _mime), do: {:error, :limit_exceeded}

  def copy(bundle_id, source, target) do
    with :ok <- writable(bundle_id),
         {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, source_key} <- Bundle.key(bundle, source),
         {:ok, target_key} <- Bundle.key(bundle, target),
         {:ok, source} <- EmbeddedESS.head(bundle.backend, source_key) do
      with_write(bundle.id, fn -> EmbeddedESS.copy(bundle.backend, source, target_key) end)
    end
  end

  def delete(bundle_id, path) do
    with :ok <- writable(bundle_id),
         {:ok, bundle} <- Bundle.capture(bundle_id),
         {:ok, key} <- Bundle.key(bundle, path),
         {:ok, source} <- EmbeddedESS.head(bundle.backend, key) do
      with_write(bundle.id, fn -> EmbeddedESS.delete(bundle.backend, source) end)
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
    with :ok <- writable(bundle_id),
         {:ok, bundle} <- Bundle.capture(bundle_id),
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

  def writable(bundle_id) do
    case Journal.control() do
      %{mode: "frozen", bundle_id: ^bundle_id} -> {:error, :migration_frozen}
      _ -> :ok
    end
  end

  @doc false
  def lock_writable(bundle_id) do
    case Repo.query!(
           "SELECT mode, bundle_id FROM gao_knowledge_legacy_state WHERE id = 1 FOR SHARE"
         ) do
      %{rows: [["frozen", ^bundle_id]]} -> {:error, :migration_frozen}
      %{rows: [[_mode, _bundle]]} -> :ok
    end
  end

  defp with_write(bundle_id, fun) do
    result =
      Repo.transaction(
        fn ->
          case lock_writable(bundle_id) do
            :ok -> fun.()
            {:error, reason} -> Repo.rollback(reason)
          end
        end,
        timeout: 60_000
      )

    case result do
      {:ok, value} -> value
      {:error, _} = error -> error
    end
  end

  defp import_entry(bundle, generation, {path, bytes}, {written, rejected}) do
    result =
      with {:ok, key} <- Bundle.key(bundle, path) do
        with_write(bundle.id, fn ->
          create(bundle.backend, generation, key, bytes, media_type(path))
        end)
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

  defp directory_entries(bundle, prefix, keys) do
    prefix_size = byte_size(prefix)

    Enum.reduce(keys, {[], []}, fn
      <<^prefix::binary-size(prefix_size), suffix::binary>> = key, {files, dirs} = acc ->
        classify_entry(
          bundle,
          key,
          fn _path ->
            case :binary.split(suffix, "/") do
              [name] ->
                classify_entry(bundle, prefix <> name, &{[&1 | files], dirs}, {files, dirs})

              [name, _rest] ->
                classify_entry(bundle, prefix <> name, &{files, [&1 | dirs]}, {files, dirs})
            end
          end,
          acc
        )

      _, acc ->
        acc
    end)
    |> then(fn {files, dirs} -> {Enum.sort(files), dirs |> Enum.uniq() |> Enum.sort()} end)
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

  defp inventory(bundle, generation, cursor, acc, remaining) do
    with {:ok, %{bucket_generation: ^generation} = page} <-
           EmbeddedESS.list_page(bundle.backend, bundle.prefix, cursor),
         {:ok, paths} <- visible_paths(bundle, page.keys),
         true <- length(paths) <= remaining do
      if page.next_cursor do
        inventory(bundle, generation, page.next_cursor, [paths | acc], remaining - length(paths))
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
