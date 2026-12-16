defmodule GSMLG.GaoKnowledge do
  @moduledoc "Reads and conditionally edits exact files within the configured knowledge bundles."

  alias GSMLG.GaoKnowledge.{Bundle, Okf, Operations, Text, Token}
  alias GSMLG.Storage.EmbeddedESS

  @read_limit 16_777_216

  def read(actor, %{"bundle" => bundle, "path" => path} = params) do
    with {:ok, _actor_id} <- actor_id(actor),
         {:ok, bundle} <- Bundle.capture(bundle),
         {:ok, key} <- Bundle.key(bundle, path),
         {:ok, revision, selection, line_count, max_bytes} <- selection(params, bundle, key),
         {:ok, source} <- EmbeddedESS.read(bundle.backend, key, revision, @read_limit),
         {:ok, page} <- Text.read(source.bytes, selection, line_count, max_bytes) do
      read_result(bundle, path, source, page, line_count, max_bytes)
    end
  end

  def read(_actor, _params), do: {:error, :invalid_input}

  @doc "Admin editor read. MCP continues to use the bounded read/2 interface."
  def read_document(actor, id, path) do
    with {:ok, _actor_id} <- actor_id(actor),
         {:ok, bundle} <- Bundle.capture(id),
         {:ok, key} <- Bundle.key(bundle, path),
         {:ok, source} <- EmbeddedESS.read(bundle.backend, key, nil, @read_limit),
         {:ok, page} <- Text.document(source.bytes) do
      read_result(bundle, path, source, page, 10_000, 262_144)
    end
  end

  def save_document(actor, id, path, token, text) do
    with {:ok, actor_id} <- actor_id(actor),
         {:ok, bundle} <- Bundle.capture(id),
         {:ok, key} <- Bundle.key(bundle, path) do
      Operations.replace_document(bundle, key, actor_id, token, text)
    end
  end

  def edit(actor, %{"bundle" => bundle, "path" => path} = params) do
    with {:ok, actor_id} <- actor_id(actor),
         {:ok, bundle} <- Bundle.capture(bundle),
         {:ok, key} <- Bundle.key(bundle, path) do
      Operations.edit(bundle, key, actor_id, params)
    end
  end

  def edit(_actor, _params), do: {:error, :invalid_input}

  defp actor_id(%{id: id}) when is_binary(id) and byte_size(id) in 1..256 do
    if String.valid?(id) and not String.contains?(id, <<0>>),
      do: {:ok, id},
      else: {:error, :forbidden}
  end

  defp actor_id(_), do: {:error, :forbidden}

  defp selection(%{"cursor" => cursor} = params, bundle, key) do
    if Enum.any?(~w(revision start_line line_count max_bytes), &Map.has_key?(params, &1)) do
      {:error, :invalid_range}
    else
      with {:ok, {bundle_id, revision, {offset, line}, line_count, max_bytes}} <-
             Token.verify(:cursor, cursor),
           true <- bundle_id == bundle.id and revision.key == key do
        {:ok, revision, {:offset, offset, line}, line_count, max_bytes}
      else
        _ -> {:error, :invalid_range}
      end
    end
  end

  defp selection(params, bundle, key) do
    with {:ok, revision} <- requested_revision(params["revision"], bundle, key) do
      {:ok, revision, {:line, Map.get(params, "start_line", 1)},
       Map.get(params, "line_count", 200), Map.get(params, "max_bytes", 65_536)}
    end
  end

  defp requested_revision(nil, _bundle, _key), do: {:ok, nil}

  defp requested_revision(token, bundle, key) do
    with {:ok, {bundle_id, %{key: ^key} = revision}} <- Token.verify(:revision, token),
         true <- bundle_id == bundle.id do
      {:ok, revision}
    else
      _ -> {:error, :version_unavailable}
    end
  end

  defp read_result(bundle, path, source, page, line_count, max_bytes) do
    revision = Bundle.revision(source)

    with {:ok, token} <- Token.sign(:revision, {bundle.id, revision}),
         {:ok, cursor} <- next_cursor(bundle.id, revision, page.next, line_count, max_bytes) do
      parsed = Okf.parse(path, source.bytes)

      {:ok,
       page
       |> Map.delete(:next)
       |> Map.merge(%{
         revision: token,
         cursor: cursor,
         version_id: source.version_id,
         digest: source.digest,
         size: source.size,
         diagnostics: parsed.diagnostics
       })}
    end
  end

  defp next_cursor(_bundle_id, _revision, nil, _line_count, _max_bytes), do: {:ok, nil}

  defp next_cursor(bundle_id, revision, next, line_count, max_bytes),
    do: Token.sign(:cursor, {bundle_id, revision, next, line_count, max_bytes})
end
