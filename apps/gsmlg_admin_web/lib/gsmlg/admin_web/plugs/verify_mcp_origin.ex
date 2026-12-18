defmodule GSMLG.AdminWeb.Plugs.VerifyMCPOrigin do
  @moduledoc """
  Validates browser Origin headers for admin MCP and Gao Knowledge requests.
  """

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    allowed = allowed_origins()

    if allowed_origin?(get_req_header(conn, "origin"), allowed) do
      # The MCP transport checks the same runtime policy a second time.
      put_private(conn, :mcp_allowed_origins, allowed)
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(403, Jason.encode!(%{message: "Forbidden Origin"}))
      |> halt()
    end
  end

  defp allowed_origin?([], _allowed), do: true
  defp allowed_origin?([origin], allowed), do: origin != "" and origin in allowed
  defp allowed_origin?(_, _allowed), do: false

  defp allowed_origins do
    configured = Application.get_env(:gsmlg_admin_web, :mcp_allowed_origins, [])
    configured ++ ["http://localhost:4111", "http://127.0.0.1:4111"]
  end
end
