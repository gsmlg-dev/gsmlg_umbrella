defmodule GSMLG.GaoKnowledge.Bundle do
  @moduledoc "Configured bundle IDs and exact S3 key boundaries."

  alias GSMLG.GaoKnowledge.Path, as: KnowledgePath
  alias GSMLG.Storage.EmbeddedESS

  def settings, do: Application.get_env(:gsmlg_gao_knowledge, :settings, %{})

  def configured do
    case settings() do
      %{enabled: true, bundles: bundles} -> bundles
      _ -> []
    end
  end

  def capture(id) when is_binary(id) do
    config = settings()

    with %{enabled: true, bundles: bundles, data_root: root} <- config,
         %{bucket: bucket} = bundle <- Enum.find(bundles, &(&1.id == id)),
         {:ok, backend} <- EmbeddedESS.capture(backend_id(root, bundle), bucket) do
      {:ok, Map.put(bundle, :backend, backend)}
    else
      nil -> {:error, :forbidden}
      {:error, _} = error -> error
      _ -> {:error, :unavailable}
    end
  end

  def capture(_), do: {:error, :forbidden}

  def backend_identity(id) do
    with %{enabled: true, data_root: root, bundles: bundles} <- settings(),
         %{bucket: _} = bundle <- Enum.find(bundles, &(&1.id == id)) do
      backend_id(root, bundle)
    else
      _ -> nil
    end
  end

  def key(%{prefix: prefix}, path) do
    with {:ok, ^path} <- KnowledgePath.validate(path),
         false <- KnowledgePath.excluded?(path),
         true <- byte_size(prefix) + byte_size(path) <= 1_024 do
      {:ok, prefix <> path}
    else
      _ -> {:error, :invalid_path}
    end
  end

  def relative_path(%{prefix: prefix}, key) when is_binary(key) do
    case key do
      <<^prefix::binary-size(byte_size(prefix)), path::binary>> -> {:ok, path}
      _ -> {:error, :invalid_path}
    end
  end

  def revision(snapshot) do
    Map.take(snapshot, [
      :backend_id,
      :bucket,
      :bucket_generation,
      :key,
      :head_revision,
      :version_id,
      :digest
    ])
  end

  def identity(value) do
    value
    |> :erlang.term_to_binary([:deterministic])
    |> hash()
    |> Base.url_encode64(padding: false)
  end

  def hash(bytes), do: :crypto.hash(:sha256, bytes)

  defp backend_id(root, bundle) do
    identity({:embedded_ess, Path.expand(root), bundle.id, bundle.bucket, bundle.prefix})
  end
end
