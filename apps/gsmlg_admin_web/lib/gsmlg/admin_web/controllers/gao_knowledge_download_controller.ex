defmodule GSMLG.AdminWeb.GaoKnowledgeDownloadController do
  use GSMLG.AdminWeb, :controller

  alias GSMLG.GaoKnowledge.{Bundle, Files}

  def show(conn, %{"bundle" => bundle, "path" => path}) when is_binary(path) do
    with true <- Enum.any?(Bundle.configured(), &(&1.id == bundle)),
         {:ok, %{bytes: bytes, content_type: content_type}} <- Files.download(bundle, path) do
      name = path |> Path.basename() |> URI.encode(&URI.char_unreserved?/1)

      conn
      |> put_resp_content_type(media_type(content_type), nil)
      |> put_resp_header("content-disposition", "attachment; filename*=UTF-8''#{name}")
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_resp(200, bytes)
    else
      false ->
        not_found(conn)

      {:error, reason}
      when reason in [:forbidden, :invalid_path, :not_found, :bucket_not_found] ->
        not_found(conn)

      {:error, :limit_exceeded} ->
        send_resp(conn, 413, "Use S3 to download files larger than 32 MiB.")

      {:error, _reason} ->
        send_resp(conn, 503, "File temporarily unavailable")
    end
  end

  def show(conn, _params), do: not_found(conn)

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
