defmodule GSMLG.Web.FileController do
  @moduledoc """
  Serves stored files publicly via streaming from S3.
  No authentication required — all active files are publicly accessible.
  """

  use GSMLG.Web, :controller

  alias GSMLG.Storage.{ByteRange, Catalog, S3Client}

  @cache_control "public, max-age=31536000, immutable"
  # Regeneration can replace the bytes served at the same variant URL.
  @variant_cache_control "public, no-cache"

  def show(conn, %{"id" => id}) do
    with {:ok, file, backend} <- fetch_active_file(id) do
      serve_file(
        conn,
        backend,
        file.s3_key,
        file.content_type,
        file.size,
        file.checksum,
        @cache_control
      )
    else
      :error -> conn |> put_status(:not_found) |> text("Not Found")
    end
  end

  def variant(conn, %{"id" => id, "variant" => variant_name}) do
    with {:ok, file, backend} <- fetch_active_file(id),
         %{"s3_key" => s3_key, "content_type" => ct, "size" => size} = variant <-
           get_in(file.variants || %{}, [variant_name]),
         true <- is_integer(size) and size >= 0 and is_binary(ct) do
      serve_file(conn, backend, s3_key, ct, size, variant["checksum"], @variant_cache_control)
    else
      _ -> conn |> put_status(:not_found) |> text("Not Found")
    end
  end

  defp fetch_active_file(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, backend} <- S3Client.capture_backend(),
         {:ok, %{status: "active"} = file} <- Catalog.fetch(id, backend: backend) do
      {:ok, file, backend}
    else
      _ -> :error
    end
  end

  defp serve_file(conn, backend, s3_key, content_type, total_size, checksum, cache_control) do
    etag = if is_binary(checksum), do: ~s("#{checksum}"), else: nil

    cond do
      etag && match_etag?(conn, etag) ->
        conn
        |> put_resp_header("etag", etag)
        |> put_resp_header("cache-control", cache_control)
        |> send_resp(304, "")

      conn.private[:gsmlg_head] ->
        conn
        |> download_headers(content_type, total_size, etag, cache_control)
        |> send_resp(200, "")

      true ->
        case requested_range(conn, total_size, etag) do
          :invalid ->
            conn
            |> put_resp_header("content-range", "bytes */#{total_size}")
            |> send_resp(416, "Range Not Satisfiable")

          range ->
            start = fn status, length, content_range ->
              conn
              |> download_headers(content_type, length, etag, cache_control)
              |> optional_header("content-range", content_range)
              |> stream_timeout()
              |> send_chunked(status)
            end

            S3Client.stream_object(backend, s3_key, total_size, range, start, &chunk/2,
              resume: true
            )
            |> finish_download(conn)
        end
    end
  end

  defp download_headers(conn, content_type, length, etag, cache_control) do
    conn
    |> put_resp_header("content-type", content_type)
    |> put_resp_header("content-length", to_string(length))
    |> put_resp_header("content-disposition", content_disposition(content_type))
    |> put_resp_header("cache-control", cache_control)
    |> put_resp_header("accept-ranges", "bytes")
    |> optional_header("etag", etag)
  end

  defp requested_range(conn, size, etag) do
    headers =
      if get_req_header(conn, "if-range") in [[], [etag]],
        do: get_req_header(conn, "range"),
        else: []

    case ByteRange.parse(headers, size) do
      {:ok, range} -> range
      result -> result
    end
  end

  defp optional_header(conn, _, nil), do: conn
  defp optional_header(conn, name, value), do: put_resp_header(conn, name, value)

  # Active large downloads can exceed the normal request lifetime. Socket
  # write and upstream read idle timeouts still bound stalled transfers.
  defp stream_timeout(%{adapter: {Gaoxy.PlugAdapter, _}} = conn),
    do: Gaoxy.HTTP.put_stream_timeout(conn, :infinity)

  defp stream_timeout(conn), do: conn

  defp finish_download({:ok, sent}, _conn), do: sent
  defp finish_download({:interrupted, :closed, sent}, _conn), do: halt(sent)
  defp finish_download({:interrupted, _, _}, _conn), do: raise("Incomplete S3 file transfer")

  defp finish_download({:error, %{http_status: 404}}, conn),
    do: send_resp(conn, 404, "Not Found")

  defp finish_download({:error, _}, conn),
    do: send_resp(conn, 502, "File temporarily unavailable")

  # SVG and HTML can execute scripts when served inline — force download.
  @unsafe_inline_types ~w(image/svg+xml text/html application/xhtml+xml)

  defp content_disposition(content_type) when content_type in @unsafe_inline_types,
    do: "attachment"

  defp content_disposition(_), do: "inline"

  defp match_etag?(conn, etag) do
    case get_req_header(conn, "if-none-match") do
      [^etag] -> true
      _ -> false
    end
  end
end
