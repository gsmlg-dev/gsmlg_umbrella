defmodule GSMLG.AdminWeb.GaoKnowledgeMCPControllerTest do
  use GSMLG.AdminWeb.ConnCase, async: false

  import GSMLG.AccountsFixtures

  alias GSMLG.AdminWeb.Guardian
  alias GSMLG.GaoKnowledge.{Bundle, Files}

  @path "/mcp/gao_knowledge"
  @headers ~w(accept authorization mcp-session-id mcp-protocol-version)

  test "authentication protects the exact two-tool registry", %{conn: conn} do
    assert conn |> rpc("tools/list", %{}) |> json_response(401)
    ready = initialize(conn)

    response = ready |> recycle(@headers) |> rpc("tools/list", %{}) |> json_response(200)

    assert response |> get_in(["result", "tools"]) |> Enum.map(& &1["name"]) |> Enum.sort() ==
             ["knowledge.edit", "knowledge.read"]

    result = call_tool(ready, "knowledge.read", %{bundle: "missing", path: "one.md"})
    assert %{"isError" => true, "structuredContent" => %{"code" => code}} = result
    assert code in ["unavailable", "forbidden"]
  end

  test "retired note API keys cannot authenticate knowledge MCP", %{conn: conn} do
    for header <- ["x-gaonote-mcp-key", "x-api-key"] do
      response =
        conn
        |> put_req_header(header, "retired-service-key")
        |> rpc("tools/list", %{})

      assert json_response(response, 401)["message"] =~ "no_resource"
    end
  end

  test "authenticated knowledge MCP preserves browser Origin checks", %{conn: conn} do
    assert {:ok, bearer, _} = Guardian.encode_and_sign(user_fixture(), %{}, token_type: "access")

    response =
      conn
      |> put_req_header("authorization", "Bearer " <> bearer)
      |> put_req_header("origin", "https://untrusted.example.test")
      |> rpc("tools/list", %{})

    assert json_response(response, 403) == %{"message" => "Forbidden Origin"}
  end

  @tag :external
  test "authenticated MCP reads, commits, and replays exact bytes against ESS", %{conn: conn} do
    assert %{enabled: true} = settings = Bundle.settings()
    bucket = "mcp-test-#{Ecto.UUID.generate()}"
    assert :ok = ExStorageService.Metadata.create_bucket(bucket)

    assert :ok =
             ExStorageService.Metadata.FilesystemNamespace.enable(bucket, directories: ["docs"])

    Application.put_env(:gsmlg_gao_knowledge, :settings, %{
      settings
      | bundles: [%{id: bucket, bucket: bucket, prefix: "docs/"}]
    })

    on_exit(fn -> Application.put_env(:gsmlg_gao_knowledge, :settings, settings) end)

    args = %{bundle: bucket, path: "note 中.md"}

    assert {:ok, _} =
             Files.upload(bucket, args.path, "---\r\ntype: Note\r\n---\r\nold", "text/markdown")

    ready = initialize(conn)

    assert %{"structuredContent" => %{"text" => text, "revision" => rev}} =
             call_tool(ready, "knowledge.read", args)

    assert text == "---\r\ntype: Note\r\n---\r\nold"

    request =
      Map.merge(args, %{
        expected_revision: rev,
        request_id: "stable",
        edits: [%{old_text: "old", new_text: "new"}]
      })

    assert %{"structuredContent" => %{"changed" => true, "operation_id" => id}} =
             call_tool(ready, "knowledge.edit", request)

    assert %{"structuredContent" => %{"operation_id" => ^id}} =
             call_tool(ready, "knowledge.edit", request)

    assert %{"isError" => true, "structuredContent" => %{"code" => "revision_conflict"}} =
             call_tool(ready, "knowledge.edit", %{request | request_id: "competing"})

    assert {:ok, %{bytes: "---\r\ntype: Note\r\n---\r\nnew"}} = Files.download(bucket, args.path)
  end

  defp initialize(conn) do
    assert {:ok, bearer, _} = Guardian.encode_and_sign(user_fixture(), %{}, token_type: "access")

    initialized =
      conn
      |> put_req_header("authorization", "Bearer " <> bearer)
      |> put_req_header("accept", "application/json, text/event-stream")
      |> rpc("initialize", %{
        protocolVersion: "2025-06-18",
        capabilities: %{},
        clientInfo: %{name: "knowledge-tools-test", version: "1"}
      })

    assert json_response(initialized, 200)["result"]["protocolVersion"] == "2025-06-18"
    assert [id] = get_resp_header(initialized, "mcp-session-id")

    ready =
      initialized
      |> recycle(@headers)
      |> put_req_header("mcp-session-id", id)
      |> put_req_header("mcp-protocol-version", "2025-06-18")
      |> post(@path, %{jsonrpc: "2.0", method: "notifications/initialized"})

    assert response(ready, 202)
    ready
  end

  defp call_tool(conn, name, args) do
    conn
    |> recycle(@headers)
    |> rpc("tools/call", %{name: name, arguments: args})
    |> json_response(200)
    |> Map.fetch!("result")
  end

  defp rpc(conn, method, params) do
    post(conn, @path, %{
      jsonrpc: "2.0",
      id: System.unique_integer([:positive]),
      method: method,
      params: params
    })
  end
end
