defmodule GSMLG.GaoKnowledge.ExternalIndex.Provider do
  @moduledoc "HTTP delivery and search for the configured external indexing service."

  alias GSMLG.GaoKnowledge.Bundle

  @doc false
  def deliver_version(note, request_id) do
    if configured?() do
      updated_at = DateTime.to_iso8601(note.updated_at)

      body = %{
        request_id: request_id,
        note: %{id: note.id, title: note.title, content: note.content, updated_at: updated_at},
        embedding: %{model: "BAAI/bge-m3", dimensions: 1024, normalize: true},
        chunking: %{
          profile: "bge-m3-markdown-v1",
          max_tokens: 1024,
          overlap_tokens: 128,
          tokenizer: "xlm-roberta"
        }
      }

      headers = [
        {"content-type", "application/json"},
        {"idempotency-key", "gao-note:#{note.id}:#{updated_at}"}
      ]

      token = config()[:search_token]

      headers =
        if is_binary(token) and token != "",
          do: [{"authorization", "Bearer #{token}"} | headers],
          else: headers

      case post_json(config()[:index_url], headers, body, 65_536) do
        {:ok, %{status: status, body: reply}}
        when status in [200, 202] and byte_size(reply) <= 65_536 ->
          case Jason.decode(reply) do
            {:ok,
             %{
               "request_id" => ^request_id,
               "note_id" => id,
               "updated_at" => ^updated_at,
               "status" => status
             }}
            when id == note.id and status in ["accepted", "completed"] ->
              {:ok, status}

            _ ->
              {:error, :invalid_index_acknowledgement}
          end

        {:ok, %{status: status}} when status in [400, 401, 422] ->
          {:cancel, {:index_request_rejected, status}}

        {:ok, %{status: status}} ->
          {:error, {:index_service_error, status}}

        {:error, _} ->
          {:error, :index_service_unavailable}
      end
    else
      {:cancel, :index_disabled}
    end
  end

  @doc false
  def hits(query, limit, label), do: fetch(query, limit, label)

  defp fetch(_query, 0, _label), do: {:ok, []}

  defp fetch(query, limit, label) do
    if String.trim(query) == "" do
      {:ok, []}
    else
      fetch_service(query, limit, label)
    end
  end

  defp fetch_service(query, limit, label) do
    case config()[:search_url] do
      url when is_binary(url) and url != "" ->
        headers = [{"content-type", "application/json"}]
        token = config()[:search_token]

        headers =
          if is_binary(token) and token != "",
            do: [{"authorization", "Bearer #{token}"} | headers],
            else: headers

        case post_json(
               url,
               headers,
               %{query: query, limit: limit, label: label},
               4_194_304
             ) do
          {:ok, %{status: 200, body: body}} when byte_size(body) <= 4_194_304 ->
            case Jason.decode(body) do
              {:ok, hits} when is_list(hits) -> {:ok, hits}
              _ -> {:error, :search_unavailable}
            end

          _ ->
            {:error, :search_unavailable}
        end

      _ ->
        {:error, :search_unavailable}
    end
  end

  defp post_json(url, headers, payload, max_bytes) do
    case Tesla.request(
           method: :post,
           url: url,
           headers: headers,
           body: Jason.encode!(payload),
           opts: [adapter: [receive_timeout: 15_000, max_body_bytes: max_bytes]]
         ) do
      {:ok, response} ->
        {:ok, %{status: response.status, body: response.body}}

      {:error, :response_limit} ->
        {:error, :response_limit}

      {:error, _} ->
        {:error, :service_unavailable}
    end
  end

  def config, do: Bundle.settings()

  defp configured?, do: is_binary(config()[:index_url]) and config()[:index_url] != ""
end
