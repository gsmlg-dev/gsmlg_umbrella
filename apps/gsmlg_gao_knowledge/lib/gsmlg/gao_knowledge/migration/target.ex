defmodule GSMLG.GaoKnowledge.Migration.Target do
  @moduledoc false

  alias GSMLG.GaoKnowledge.{Archive, Bundle}
  alias GSMLG.GaoKnowledge.Migration.Plan
  alias GSMLG.Storage.EmbeddedESS

  def capture(id, _opts) do
    with {:ok, bundle} <- Bundle.capture(id),
         {:ok, generation} <- EmbeddedESS.generation(bundle.backend) do
      identity = %{
        "bundle" => bundle.id,
        "bucket" => bundle.bucket,
        "generation" => generation,
        "prefix" => bundle.prefix,
        "backend" => bundle.backend.backend_id
      }

      {:ok, %{bundle: bundle, identity: identity}}
    end
  end

  def preflight(context, paths) do
    with {:ok, keys} <- target_keys(context.bundle, paths),
         {:ok, occupied} <- inventory(context, nil, []),
         {:ok, conflicts} <- Archive.preflight_paths(Map.keys(keys), occupied) do
      {:ok, Enum.map(conflicts, &%{&1 | path: Map.fetch!(keys, &1.path)})}
    end
  end

  def validate_namespace(context) do
    with {:ok, keys} <- inventory(context, nil, []), do: Archive.validate_paths(keys)
  end

  def prepare(context, path, bytes, content_type, operation_id) do
    with {:ok, key} <- Bundle.key(context.bundle, path) do
      operation =
        EmbeddedESS.prepare_create(
          context.bundle.backend,
          context.identity["generation"],
          key,
          bytes,
          content_type,
          operation_id
        )

      {:ok, Map.delete(operation, :bytes)}
    end
  end

  def commit(context, operation, bytes) do
    EmbeddedESS.commit(context.bundle.backend, Map.put(operation, :bytes, bytes))
  end

  def read(context, path) do
    with {:ok, key} <- Bundle.key(context.bundle, path),
         {:ok, snapshot} <- EmbeddedESS.read(context.bundle.backend, key),
         {:ok, selection} <- snapshot(context, snapshot) do
      {:ok, %{selection | "digest" => Plan.digest(snapshot.bytes)}}
    end
  end

  defp target_keys(bundle, paths) do
    Enum.reduce_while(paths, {:ok, %{}}, fn path, {:ok, keys} ->
      case Bundle.key(bundle, path) do
        {:ok, key} ->
          {:cont, {:ok, Map.put(keys, key, path)}}

        {:error, reason} ->
          {:halt, {:error, [%{code: :invalid_target_path, path: path, reason: reason}]}}
      end
    end)
  end

  # Include the entire dedicated bucket so an occupied bundle-prefix ancestor
  # is checked along with the files and implicit directories inside the bundle.
  defp inventory(
         %{bundle: bundle, identity: %{"generation" => generation}} = context,
         cursor,
         acc
       ) do
    case EmbeddedESS.list_page(bundle.backend, "", cursor) do
      {:ok, %{keys: keys, bucket_generation: ^generation, next_cursor: nil}} ->
        {:ok, Enum.concat(Enum.reverse([keys | acc]))}

      {:ok, %{keys: keys, bucket_generation: ^generation, next_cursor: next}} ->
        inventory(context, next, [keys | acc])

      {:ok, _} ->
        {:error, :migration_target_changed}

      {:error, _} = error ->
        error
    end
  end

  defp snapshot(
         %{identity: %{"generation" => generation}},
         %{bucket_generation: generation} = snapshot
       ) do
    {:ok,
     %{
       "revision" => snapshot.head_revision,
       "version" => snapshot.version_id,
       "digest" => snapshot.digest
     }}
  end

  defp snapshot(_context, _snapshot), do: {:error, :migration_target_changed}
end
