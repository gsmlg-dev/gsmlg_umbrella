defmodule GSMLG.AdminWeb.GaoKnowledgeMCPControllerTest do
  use GSMLG.AdminWeb.ConnCase, async: false

  import GSMLG.AccountsFixtures
  import GSMLG.AdminWeb.GaoKnowledgeFixtures

  alias GSMLG.AdminWeb.Guardian
  alias GSMLG.GaoKnowledge.{Bundle, Files, Projections}

  @path "/mcp/gao_knowledge"
  @headers ~w(accept authorization origin mcp-session-id mcp-protocol-version)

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

  test "Gao Knowledge MCP requires an access token issued by Admin", %{conn: conn} do
    user = user_fixture()

    for {module, type} <- [
          {GSMLG.Web.Guardian, "access"},
          {Guardian, "refresh"},
          {Guardian, "gao_knowledge_sync"}
        ] do
      {:ok, token, _} = module.encode_and_sign(user, %{}, token_type: type)

      response =
        conn |> put_req_header("authorization", "Bearer " <> token) |> rpc("tools/list", %{})

      assert json_response(response, 401)
    end
  end

  test "authenticated knowledge MCP preserves browser Origin checks", %{conn: conn} do
    assert {:ok, bearer, _} = Guardian.encode_and_sign(user_fixture(), %{}, token_type: "access")

    for origins <- [
          [""],
          ["https://untrusted.example.test"],
          ["http://localhost:4111", "https://untrusted.example.test"]
        ] do
      headers = Enum.map(origins, &{"origin", &1})

      response =
        %{conn | req_headers: headers ++ conn.req_headers}
        |> put_req_header("authorization", "Bearer " <> bearer)
        |> rpc("tools/list", %{})

      assert json_response(response, 403) == %{"message" => "Forbidden Origin"}
    end
  end

  for origin <- ["http://localhost:4111", "https://admin.example.test"] do
    test "MCP initializes and lists tools from allowed origin #{origin}", %{conn: conn} do
      previous = Application.fetch_env(:gsmlg_admin_web, :mcp_allowed_origins)
      Application.put_env(:gsmlg_admin_web, :mcp_allowed_origins, ["https://admin.example.test"])

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:gsmlg_admin_web, :mcp_allowed_origins, value)
          :error -> Application.delete_env(:gsmlg_admin_web, :mcp_allowed_origins)
        end
      end)

      ready = conn |> put_req_header("origin", unquote(origin)) |> initialize()
      response = ready |> recycle(@headers) |> rpc("tools/list", %{}) |> json_response(200)
      assert length(response["result"]["tools"]) == 2
    end
  end

  test "an initialized session accepts a GET requesting only its SSE stream", %{conn: conn} do
    ready = initialize(conn)
    # Close the in-process stream as soon as the transport has opened it.
    send(self(), :close_sse)

    stream =
      ready |> recycle(@headers) |> put_req_header("accept", "text/event-stream") |> get(@path)

    assert stream.status == 200
    assert ["text/event-stream" <> _] = get_resp_header(stream, "content-type")
    assert get_resp_header(stream, "mcp-session-id") == get_req_header(ready, "mcp-session-id")
  end

  test "modern MCP stays stateless and POST-only with the same Origin policy", %{conn: conn} do
    {:ok, bearer, _} = Guardian.encode_and_sign(user_fixture(), %{}, token_type: "access")

    client =
      conn
      |> put_req_header("authorization", "Bearer " <> bearer)
      |> put_req_header("origin", "http://127.0.0.1:4111")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", "tools/list")

    meta = %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientInfo" => %{name: "test", version: "1.0.0"},
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }

    response = rpc(client, "tools/list", %{_meta: meta})

    assert %{"result" => %{"tools" => [_, _], "resultType" => "complete"}} =
             json_response(response, 200)

    assert get_resp_header(response, "mcp-session-id") == []
    assert client |> put_req_header("accept", "text/event-stream") |> get(@path) |> response(405)
  end

  @tag :external
  test "large diagnostic lists are bounded on the first read and omitted on continuation", %{
    conn: conn
  } do
    bucket = knowledge_bundle()
    log = Enum.map_join(1..5_000, &"## Imported entry #{&1}\n\n")
    assert {:ok, _} = Files.upload(bucket, "log.md", log, "text/markdown")
    ready = initialize(conn)
    args = %{bundle: bucket, path: "log.md"}
    result = call_tool(ready, "knowledge.read", Map.put(args, :max_bytes, 64))
    page = result["structuredContent"]
    assert page["text"] == binary_part(log, 0, 64)
    assert length(page["diagnostics"]) in 1..30
    assert byte_size(Jason.encode!(page["diagnostics"])) <= 8_192
    assert page["diagnostics_truncated"] == true
    assert byte_size(Jason.encode!(result)) < 32_768

    next =
      call_tool(ready, "knowledge.read", Map.put(args, :cursor, page["cursor"]))[
        "structuredContent"
      ]

    assert next["text"] == binary_part(log, 64, 64)
    assert next["revision"] == page["revision"]
    assert next["diagnostics"] == []
    assert next["diagnostics_omitted"] == true
  end

  @tag :external
  test "the semantic status of an edit only describes its own revision", %{conn: conn} do
    bucket = knowledge_bundle()
    previous = Application.fetch_env(:tesla, :adapter)
    Application.put_env(:tesla, :adapter, Tesla.Mock)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tesla, :adapter, value)
        :error -> Application.delete_env(:tesla, :adapter)
      end
    end)

    Application.put_env(
      :gsmlg_gao_knowledge,
      :settings,
      Map.merge(Bundle.settings(), %{
        semantic_index: true,
        index_url: "http://unused.test/index",
        search_url: "http://unused.test/search"
      })
    )

    Tesla.Mock.mock_global(fn %{url: "http://unused.test/index", body: body} ->
      request = Jason.decode!(body)
      note = request["note"]

      %Tesla.Env{
        status: 200,
        body:
          Jason.encode!(%{
            request_id: request["request_id"],
            note_id: note["id"],
            updated_at: note["updated_at"],
            status: "completed"
          })
      }
    end)

    ready = initialize(conn)
    args = %{bundle: bucket, path: "indexed.md"}

    assert {:ok, _} =
             Files.upload(bucket, args.path, "---\ntype: Note\n---\nfirst", "text/markdown")

    scan(bucket)
    old = Projections.file(bucket, args.path).revision
    rev = call_tool(ready, "knowledge.read", args)["structuredContent"]["revision"]

    request =
      Map.merge(args, %{
        expected_revision: rev,
        request_id: "indexed",
        edits: [%{old_text: "first", new_text: "second"}]
      })

    changed = call_tool(ready, "knowledge.edit", request)["structuredContent"]
    assert changed["changed"]
    assert changed["index_state"] == "queued"
    assert changed["semantic_index"]["status"] == "queued"
    refute changed["semantic_index"]["indexed_revision"]
    scan(bucket)
    current = Projections.file(bucket, args.path).revision
    refute current == old
    replay = call_tool(ready, "knowledge.edit", request)["structuredContent"]
    assert replay["operation_id"] == changed["operation_id"]
    assert replay["semantic_index"]["status"] == "ready"
    assert replay["semantic_index"]["indexed_revision"] == current
  end

  @tag :external
  test "ordinary Markdown is not reported as queued for semantic indexing", %{conn: conn} do
    bucket = knowledge_bundle()

    Application.put_env(
      :gsmlg_gao_knowledge,
      :settings,
      Map.merge(Bundle.settings(), %{
        semantic_index: true,
        index_url: "http://unused.test/index",
        search_url: "http://unused.test/search"
      })
    )

    ready = initialize(conn)
    args = %{bundle: bucket, path: "plain.md"}
    assert {:ok, _} = Files.upload(bucket, args.path, "before", "text/markdown")
    rev = call_tool(ready, "knowledge.read", args)["structuredContent"]["revision"]

    request =
      Map.merge(args, %{
        expected_revision: rev,
        request_id: "plain",
        edits: [%{old_text: "before", new_text: "after"}]
      })

    assert call_tool(ready, "knowledge.edit", request)["structuredContent"]["committed"]
    scan(bucket)
    result = call_tool(ready, "knowledge.edit", request)["structuredContent"]
    assert result["index_state"] == "ready"
    assert result["semantic_index"]["status"] == "unavailable"
  end

  @tag :external
  test "authenticated MCP reads, commits, and replays exact bytes against ESS", %{conn: conn} do
    bucket = knowledge_bundle()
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

    input = %{
      bundle: bucket,
      path: args.path,
      expectedRevision: rev,
      requestId: "stable",
      edits: [%{oldText: "old", newText: "new"}]
    }

    query = "mutation($input: EditInput!) { edit(input: $input) { operationId } }"

    assert %{"data" => %{"edit" => %{"operationId" => ^id}}} =
             ready
             |> recycle(["authorization"])
             |> put_req_header("content-type", "application/json")
             |> post(
               "/api/gao_knowledge/graphql",
               Jason.encode!(%{query: query, variables: %{input: input}})
             )
             |> json_response(200)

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
