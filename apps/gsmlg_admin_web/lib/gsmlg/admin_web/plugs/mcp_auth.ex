defmodule GSMLG.AdminWeb.Plugs.MCPAuth do
  @moduledoc "Authenticates admin MCP requests using Guardian access tokens."

  import Plug.Conn

  alias GSMLG.AdminWeb.Guardian.ApiAuthErrorHandler

  def init(opts), do: opts

  def call(conn, _opts) do
    case bearer_token(conn) do
      nil ->
        unauthorized(conn, {:unauthorized, :no_resource})

      token ->
        case GSMLG.AdminWeb.Guardian.resource_from_token(token, %{"typ" => "access"}, []) do
          {:ok, user, _claims} ->
            conn
            |> GSMLG.AdminWeb.Guardian.Plug.put_current_resource(user)
            |> assign(:actor, user)

          {:error, reason} ->
            unauthorized(conn, {:invalid_token, reason})
        end
    end
  end

  defp bearer_token(conn) do
    token =
      case conn |> get_req_header("authorization") |> List.first() do
        "Bearer " <> token -> String.trim(token)
        "bearer " <> token -> String.trim(token)
        _ -> nil
      end

    if token != "", do: token
  end

  defp unauthorized(conn, reason) do
    conn
    |> ApiAuthErrorHandler.auth_error(reason, [])
    |> halt()
  end
end
