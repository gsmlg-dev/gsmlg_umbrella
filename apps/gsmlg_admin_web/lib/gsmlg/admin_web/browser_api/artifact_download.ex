defmodule GSMLG.AdminWeb.BrowserAPI.ArtifactDownload do
  @moduledoc false

  import Plug.Conn

  alias GSMLG.AdminWeb.BrowserAPI.Response
  alias GSMLG.Browser
  alias GSMLG.Browser.Error

  @media_type ~r{\A[a-z0-9][a-z0-9!#$&^_.+-]*/[a-z0-9][a-z0-9!#$&^_.+-]*\z}i

  def send(conn, actor, artifact_id, mode \\ :api) do
    start = fn artifact, status, length, content_range ->
      conn
      |> artifact_headers(artifact, mode)
      |> maybe_content_range(content_range)
      |> put_resp_header("content-length", Integer.to_string(length))
      |> start_response(status, length)
    end

    case Browser.stream_artifact(
           actor,
           artifact_id,
           get_req_header(conn, "range"),
           start,
           &chunk/2,
           resume: true
         ) do
      {:ok, sent} -> sent
      {:interrupted, :closed, sent} -> halt(sent)
      {:interrupted, _, _} -> exit({:shutdown, :browser_artifact_read_failed})
      {:invalid_range, artifact} -> invalid_range(conn, artifact, mode)
      {:error, %Error{} = error} -> download_error(conn, error, mode)
    end
  end

  defp start_response(conn, status, 0), do: send_resp(conn, status, "")

  defp start_response(%{adapter: {Gaoxy.PlugAdapter, _}} = conn, status, _length) do
    # Keep the socket write idle deadline for stalled clients.
    conn |> Gaoxy.HTTP.put_stream_timeout(:infinity) |> send_chunked(status)
  end

  defp start_response(conn, status, _length), do: send_chunked(conn, status)

  defp download_error(conn, error, :api), do: Response.from_browser(conn, error)

  defp download_error(conn, %Error{code: code}, :web)
       when code in ["not_found", "artifact_not_verified"],
       do: send_resp(conn, 404, "Not found")

  defp download_error(conn, _, :web), do: send_resp(conn, 503, "Browser artifact unavailable")

  defp artifact_headers(conn, artifact, :web) do
    encoded_filename = URI.encode(artifact.filename, &URI.char_unreserved?/1)

    conn
    |> put_resp_header("content-type", media_type(artifact.content_type))
    |> put_resp_header(
      "content-disposition",
      "attachment; filename=browser-artifact; filename*=UTF-8''#{encoded_filename}"
    )
    |> put_resp_header("accept-ranges", "bytes")
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("x-artifact-sha256", artifact.sha256)
  end

  defp artifact_headers(conn, artifact, :api) do
    conn
    |> put_resp_header("content-type", media_type(artifact.content_type))
    |> put_resp_header("accept-ranges", "bytes")
    |> put_resp_header("content-disposition", content_disposition(artifact.filename))
    |> Response.security_headers()
  end

  defp maybe_content_range(conn, nil), do: conn
  defp maybe_content_range(conn, range), do: put_resp_header(conn, "content-range", range)

  defp invalid_range(conn, artifact, mode) do
    conn =
      conn
      |> artifact_headers(artifact, mode)
      |> put_resp_header("content-range", "bytes */#{artifact.size}")

    case mode do
      :web ->
        send_resp(conn, 416, "")

      :api ->
        Response.error(
          conn,
          416,
          "artifact",
          "invalid_range",
          "The requested Browser artifact range is invalid.",
          false,
          "correct_request"
        )
    end
  end

  defp media_type(value) when is_binary(value) do
    if String.valid?(value) and Regex.match?(@media_type, value),
      do: String.downcase(value),
      else: "application/octet-stream"
  end

  defp media_type(_value), do: "application/octet-stream"

  defp content_disposition(filename) do
    filename =
      if is_binary(filename) and String.valid?(filename),
        do: Path.basename(filename),
        else: "artifact"

    fallback =
      filename
      |> String.to_charlist()
      |> Enum.map_join(fn
        character when character in 0x20..0x7E and character not in [?", ?\\] -> <<character>>
        _unsafe -> "_"
      end)
      |> case do
        "" -> "artifact"
        safe -> safe
      end

    encoded = URI.encode(filename, &URI.char_unreserved?/1)
    ~s(attachment; filename="#{fallback}"; filename*=UTF-8''#{encoded})
  end
end
