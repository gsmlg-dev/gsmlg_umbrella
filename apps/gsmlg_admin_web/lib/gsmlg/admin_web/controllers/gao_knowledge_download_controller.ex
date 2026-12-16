defmodule GSMLG.AdminWeb.GaoKnowledgeDownloadController do
  use GSMLG.AdminWeb, :controller

  alias GSMLG.GaoKnowledge.{Bundle, Files}
  alias GSMLG.Storage.{ByteRange, EmbeddedESS}

  def show(conn, %{"bundle" => bundle, "path" => path}) when is_binary(path) do
    with true <- Enum.any?(Bundle.configured(), &(&1.id == bundle)),
         {:ok, backend, head} <- Files.download_head(bundle, path),
         etag = ~s("#{head.digest}"),
         {:ok, status, range} <- requested_range(conn, head.size, etag),
         {:ok, source} <- EmbeddedESS.open_source(backend, head, range) do
      name = path |> Path.basename() |> URI.encode(&URI.char_unreserved?/1)

      conn
      |> put_resp_content_type(media_type(head.content_type), nil)
      |> put_resp_header("content-disposition", "attachment; filename*=UTF-8''#{name}")
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("accept-ranges", "bytes")
      |> put_resp_header("etag", etag)
      |> content_range(range, head.size)
      |> send_source(status, source)
    else
      false ->
        not_found(conn)

      {:error, {:invalid_range, size}} ->
        conn |> put_resp_header("content-range", "bytes */#{size}") |> send_resp(416, "")

      {:error, reason}
      when reason in [:forbidden, :invalid_path, :not_found, :bucket_not_found] ->
        not_found(conn)

      {:error, _reason} ->
        send_resp(conn, 503, "File temporarily unavailable")
    end
  end

  def show(conn, _params), do: not_found(conn)

  defp requested_range(conn, size, etag) do
    headers =
      if get_req_header(conn, "if-range") in [[], [etag]],
        do: get_req_header(conn, "range"),
        else: []

    case ByteRange.parse(headers, size) do
      :full -> {:ok, 200, nil}
      {:ok, {first, last}} -> {:ok, 206, {first, last - first + 1}}
      :invalid -> {:error, {:invalid_range, size}}
    end
  end

  defp content_range(conn, nil, _size), do: conn

  defp content_range(conn, {offset, length}, size),
    do: put_resp_header(conn, "content-range", "bytes #{offset}-#{offset + length - 1}/#{size}")

  defp send_source(conn, status, {:file, _, _, 0}), do: send_resp(conn, status, "")

  defp send_source(conn, status, {:file, path, offset, length}),
    do: send_file(conn, status, path, offset, length)

  defp send_source(conn, status, {:stream, _, size} = source) do
    conn = send_chunked(conn, status)

    case EmbeddedESS.reduce_source(source, {conn, size}, &send_chunk/2) do
      {:ok, {conn, 0}} -> conn
      {:error, :closed, {conn, _}} -> halt(conn)
      _ -> raise "Incomplete knowledge file transfer"
    end
  end

  defp send_chunk(bytes, {conn, remaining} = acc) when byte_size(bytes) <= remaining do
    case chunk(conn, bytes) do
      {:ok, conn} -> {:cont, {conn, remaining - byte_size(bytes)}}
      {:error, reason} -> {:halt, reason, acc}
    end
  end

  defp send_chunk(_, acc), do: {:halt, :invalid_size, acc}

  defp not_found(conn), do: send_resp(conn, 404, "File not found")

  defp media_type(content_type) do
    case Plug.Conn.Utils.media_type(content_type || "") do
      {:ok, type, subtype, _params} when type != "*" and subtype != "*" ->
        "#{type}/#{subtype}"

      _invalid ->
        "application/octet-stream"
    end
  end
end
