defmodule GSMLG.AdminWeb.GaoKnowledgeGraphQLController do
  use GSMLG.AdminWeb, :controller

  alias GSMLG.AdminWeb.GaoKnowledgeSchema

  def execute(conn, _params) do
    with [content_type] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _} <- Plug.Conn.Utils.content_type(content_type) do
      run(conn, conn.body_params)
    else
      _ -> error(conn, 415, "Expected an application/json request body")
    end
  end

  defp run(conn, %{"query" => query} = body)
       when is_binary(query) and byte_size(query) in 1..65_536 do
    variables = if is_nil(body["variables"]), do: %{}, else: body["variables"]
    name = body["operationName"]

    if is_map(variables) and (is_nil(name) or is_binary(name)) do
      options = [
        variables: variables,
        operation_name: name,
        context: %{actor: conn.assigns.actor},
        token_limit: 5_000,
        analyze_complexity: true,
        max_complexity: 500
      ]

      case Absinthe.run(query, GaoKnowledgeSchema, options) do
        {:ok, result} -> json(conn, result)
        {:error, _} -> error(conn, 400, "Invalid GraphQL document")
      end
    else
      error(conn, 400, "Invalid GraphQL variables or operationName")
    end
  end

  defp run(conn, _), do: error(conn, 400, "Expected a GraphQL query of up to 65536 bytes")

  defp error(conn, status, message) do
    conn |> put_status(status) |> json(%{errors: [%{message: message}]})
  end
end
