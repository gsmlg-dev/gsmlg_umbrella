defmodule GSMLG.GaoKnowledge.Sync do
  @moduledoc "Bundle-scoped offline file synchronization. File bytes travel via signed S3."

  alias GSMLG.GaoKnowledge.{Bundle, Token}
  alias GSMLG.GaoKnowledge.Sync.{Commit, Journal}
  alias GSMLG.Storage.EmbeddedESS

  def request(%{id: actor}, id, action, params)
      when is_binary(actor) and byte_size(actor) in 1..256 and is_map(params) do
    with {:ok, bundle} <- Bundle.capture(id),
         {:ok, generation} <- EmbeddedESS.generation(bundle.backend),
         source = Bundle.identity({bundle.backend.backend_id, generation}),
         {:ok, scope} <- Token.sign(:sync_scope, {source, actor}) do
      ctx = %{bundle: bundle, actor: actor, generation: generation, source: source, scope: scope}
      dispatch(ctx, action, params)
    end
  end

  def request(_, _, _, _), do: {:error, :forbidden}

  defp dispatch(ctx, action, params) when action in [:baseline, :changes],
    do: Journal.page(ctx, action, params)

  defp dispatch(%{scope: scope} = ctx, :download, %{
         "scope" => scope,
         "path" => path,
         "revision" => token
       }) do
    with {:ok, key} <- Bundle.key(ctx.bundle, path),
         {:ok, {id, %{key: ^key} = revision}} when id == ctx.bundle.id <-
           Token.verify(:revision, token),
         :ok <- EmbeddedESS.available(ctx.bundle.backend, key, revision) do
      {:ok,
       %{
         bucket: ctx.bundle.bucket,
         key: key,
         version_id: revision.version_id,
         sha256: revision.digest
       }}
    else
      {:error, :invalid_path} = error ->
        error

      {:error, reason} when reason not in [:invalid_token, :version_unavailable] ->
        {:error, :unavailable}

      _ ->
        {:error, :version_unavailable}
    end
  end

  defp dispatch(%{scope: scope} = ctx, action, %{"scope" => scope} = params)
       when action in [:stage, :commit, :receipt] do
    Commit.request(ctx, action, params)
  end

  defp dispatch(%{scope: current}, _, %{"scope" => given}) when given != current,
    do: {:error, :scope_changed}

  defp dispatch(_, _, _), do: {:error, :invalid_input}
end
