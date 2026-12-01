defmodule GSMLG.GaoKnowledge.Migration.Target do
  @moduledoc false

  alias GSMLG.GaoKnowledge.Bundle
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

  def head(context, path) do
    with {:ok, key} <- Bundle.key(context.bundle, path),
         {:ok, snapshot} <- EmbeddedESS.head(context.bundle.backend, key) do
      snapshot(context, snapshot)
    end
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
