defmodule GSMLG.Web.ApiRouteSurfaceTest do
  use GSMLG.Web.ConnCase

  @removed_routes [
    {:post, "/api/sign_in"},
    {:post, "/api/sign_up"},
    {:delete, "/api/sign_out"},
    {:get, "/api/blogs/:id"},
    {:post, "/api/blogs"},
    {:put, "/api/blogs/:id"},
    {:delete, "/api/blogs/:id"}
  ]

  @retired_note_api_routes [
    {:get, "/api/notes"},
    {:post, "/api/notes"},
    {:get, "/api/notes/count"},
    {:post, "/api/notes/search"},
    {:get, "/api/notes/:id"},
    {:put, "/api/notes/:id"},
    {:delete, "/api/notes/:id"},
    {:get, "/api/notes/:id/raw"},
    {:get, "/api/notes/:id/export/pdf"},
    {:get, "/api/notes/:note_id/attachments/*path"},
    {:post, "/api/notes/bulk-labels"},
    {:post, "/api/notes/batch-labels"},
    {:post, "/api/notes/batch-delete"},
    {:get, "/api/trash"},
    {:post, "/api/trash/restore"},
    {:delete, "/api/trash/:id"},
    {:get, "/api/labels"},
    {:post, "/api/labels"},
    {:put, "/api/labels/:key"},
    {:delete, "/api/labels/:key"},
    {:get, "/api/dashboard"},
    {:get, "/api/export/capabilities"},
    {:post, "/api/render"},
    {:get, "/api/gao_notes"},
    {:post, "/api/gao_notes"},
    {:get, "/api/gao_notes/label_settings"},
    {:get, "/api/gao_notes/:id"},
    {:put, "/api/gao_notes/:id"},
    {:patch, "/api/gao_notes/:id"},
    {:get, "/api/gao_notes/:note_id/attachments/*path"}
  ]

  test "does not register removed auth or blog API routes" do
    routes =
      GSMLG.Web.Router
      |> Phoenix.Router.routes()
      |> MapSet.new(&{&1.verb, &1.path})

    assert MapSet.disjoint?(routes, MapSet.new(@removed_routes))
  end

  test "does not register the retired note product HTTP routes" do
    routes =
      GSMLG.Web.Router
      |> Phoenix.Router.routes()
      |> MapSet.new(&{&1.verb, &1.path})

    retired_routes = [{:get, "/notes/:id/content"}, {:*, "/mcp"}] ++ @retired_note_api_routes
    assert MapSet.disjoint?(routes, MapSet.new(retired_routes))
  end

  test "retired note APIs reach the ordinary JSON 404 fallback" do
    for {method, template} <- @retired_note_api_routes do
      path =
        template
        |> String.replace(":note_id", "retired-note")
        |> String.replace(":id", "retired-note")
        |> String.replace(":key", "retired-label")
        |> String.replace("*path", "docs/file.txt")

      conn = dispatch(build_conn(), @endpoint, method, path, %{})

      assert %{"errors" => %{"detail" => "Not Found"}} = json_response(conn, 404)
    end
  end

  test "retired content and MCP GET requests return 404" do
    for path <- ["/notes/retired-note/content", "/mcp", "/mcp/messages"] do
      conn = get(build_conn(), path)
      assert html_response(conn, 404)
    end
  end

  test "retired MCP POST and DELETE requests have no mounted transport" do
    for method <- [:post, :delete] do
      conn =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> dispatch(
          @endpoint,
          method,
          "/mcp",
          Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/list"})
        )

      assert response(conn, 404)
    end
  end

  test "removed API routes use the existing JSON 404 response" do
    for {method, path} <- [
          {:post, "/api/sign_in"},
          {:post, "/api/sign_up"},
          {:delete, "/api/sign_out"},
          {:get, "/api/blogs/missing"},
          {:post, "/api/blogs"},
          {:put, "/api/blogs/missing"},
          {:delete, "/api/blogs/missing"}
        ] do
      conn = dispatch(build_conn(), @endpoint, method, path, %{})

      assert %{"errors" => %{"detail" => "Not Found"}} = json_response(conn, 404)
    end
  end

  test "the public supervisor starts telemetry and its endpoint" do
    child_ids =
      GSMLG.Web.Supervisor
      |> Supervisor.which_children()
      |> Enum.map(&elem(&1, 0))

    assert MapSet.new(child_ids) == MapSet.new([GSMLG.Web.Telemetry, GSMLG.Web.Endpoint])
  end
end
