defmodule GSMLG.GaoKnowledge.History do
  @moduledoc "Read retained ESS versions and publish an older version as a new head."

  alias GSMLG.GaoKnowledge.{Bundle, Files, Token}
  alias GSMLG.Storage.EmbeddedESS

  def list(id, path) do
    with {:ok, bundle} <- Bundle.capture(id),
         {:ok, key} <- Bundle.key(bundle, path),
         {:ok, revision} <- EmbeddedESS.listing_revision(bundle.backend),
         {:ok, head} <- EmbeddedESS.head(bundle.backend, key),
         {:ok, state, versions} <- EmbeddedESS.versions(bundle.backend, key),
         {:ok, ^revision} <- EmbeddedESS.listing_revision(bundle.backend),
         {:ok, rows} <- rows(versions, head) do
      {:ok, %{state: state, versions: rows, snapshot: Files.snapshot(bundle, revision)}}
    else
      {:ok, _} -> {:error, :directory_changed}
      {:error, _} = error -> error
    end
  end

  def enable(id, snapshot) do
    with {:ok, bundle} <- Bundle.capture(id),
         {:ok, {generation, _} = revision} <- EmbeddedESS.listing_revision(bundle.backend),
         true <- Files.snapshot(bundle, revision) == snapshot do
      EmbeddedESS.enable_versioning(bundle.backend, generation)
    else
      false -> {:error, :directory_changed}
      {:error, _} = error -> error
    end
  end

  def restore(id, path, token) do
    with {:ok, {expected, old}} <- Token.verify(:history, token),
         {:ok, bundle} <- Bundle.capture(id),
         {:ok, key} <- Bundle.key(bundle, path),
         true <- key == expected.key and bundle.backend.backend_id == expected.backend_id,
         {:ok, current} <- EmbeddedESS.head(bundle.backend, key),
         true <- expected == Bundle.revision(current),
         {:ok, :enabled, versions} <- EmbeddedESS.versions(bundle.backend, key),
         %{} = version <- Enum.find(versions, &(Bundle.identity(&1) == old)),
         true <- version.version_id != current.version_id do
      EmbeddedESS.restore_version(bundle.backend, current, version)
    else
      {:error, :invalid_token} -> {:error, :version_unavailable}
      {:error, _} = error -> error
      {:ok, _, _} -> {:error, :versioning_disabled}
      nil -> {:error, :version_unavailable}
      false -> {:error, :revision_conflict}
    end
  end

  defp rows(versions, head) do
    Enum.reduce_while(versions, {:ok, []}, fn version, {:ok, acc} ->
      case Token.sign(:history, {Bundle.revision(head), Bundle.identity(version)}) do
        {:ok, token} ->
          row = %{
            version_id: version.version_id,
            current?: version.version_id == head.version_id,
            modified_at: version[:updated_at] || version[:created_at],
            size: version.size,
            token: token
          }

          {:cont, {:ok, [row | acc]}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end
end
