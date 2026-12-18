defmodule GSMLG.AdminWeb.GaoKnowledgeGraphQLControllerTest do
  use GSMLG.AdminWeb.ConnCase, async: false

  import GSMLG.AccountsFixtures
  import GSMLG.AdminWeb.GaoKnowledgeFixtures

  alias GSMLG.AdminWeb.Guardian
  alias GSMLG.GaoKnowledge.Files

  @path "/api/gao_knowledge/graphql"
  @edit """
  mutation Edit($input: EditInput!) {
    edit(input: $input) {
      committed changed operationId revision freshReadRequired indexState
      semanticIndex { status }
      summary { beforeBytes afterBytes replacementCount diagnostics { code } diagnosticsTruncated }
    }
  }
  """

  test "only an admin access bearer can execute a query, with the admin Origin policy", %{
    conn: conn
  } do
    body = %{query: "{ bundles { id } }"}
    user = user_fixture()

    for client <- [
          conn,
          authorized(conn, user, Guardian, "refresh"),
          authorized(conn, user, Guardian, "gao_knowledge_sync"),
          authorized(conn, user, GSMLG.Web.Guardian)
        ] do
      response = post_json(client, body)
      assert json_response(response, 401)
      assert get_resp_header(response, "cache-control") == ["private, no-store"]
    end

    ready = authorized(conn, user)

    denied =
      ready |> put_req_header("origin", "https://untrusted.example.test") |> post_json(body)

    assert json_response(denied, 403) == %{"message" => "Forbidden Origin"}

    response = ready |> put_req_header("origin", "http://localhost:4111") |> post_json(body)
    assert %{"data" => %{"bundles" => _}} = json_response(response, 200)
    assert get_resp_header(response, "cache-control") == ["private, no-store"]
    assert get_resp_header(response, "x-content-type-options") == ["nosniff"]

    ["Bearer " <> token] = get_req_header(ready, "authorization")
    assert {:ok, _claims} = Guardian.revoke(token)
    assert ready |> post_json(body) |> json_response(401)
  end

  test "requires a single JSON document and validates GraphQL before resolving", %{conn: conn} do
    ready = authorized(conn)

    assert %{"data" => %{"bundles" => _}} =
             execute(ready, "{ bundles { id } }", nil)

    for body <- [
          %{},
          %{query: 42},
          %{query: "{ bundles { id } }", variables: []},
          %{query: "{ bundles { id } }", variables: false},
          %{query: "{ bundles { id } }", operationName: 123},
          [%{query: "{ bundles { id } }"}]
        ] do
      assert %{"errors" => [_]} = ready |> post_json(body) |> json_response(400)
    end

    assert ready |> post(@path, %{query: "{ bundles { id } }"}) |> json_response(415)
    assert %{"errors" => [_ | _]} = execute(ready, "{")
    assert %{"errors" => [_ | _]} = execute(ready, "{ bundles { bucket } }")

    assert %{"errors" => [_ | _]} =
             execute(
               ready,
               "mutation { edit(input: {bundle: \"b\", path: \"p\"}) { committed } }"
             )
  end

  @tag :external
  test "retained reads stay pinned and old edit receipts never return a newer revision", %{
    conn: conn
  } do
    id = knowledge_bundle()
    assert :ok = ExStorageService.Storage.Versioning.set_versioning(id, :enabled)
    assert {:ok, _} = Files.upload(id, "log.md", "## Original\n", "text/markdown")
    ready = authorized(conn)

    query = """
    query Version($bundle: String!, $revision: String) {
      read(bundle: $bundle, path: "log.md", revision: $revision) {
        text revision diagnostics { code location { line column } }
      }
    }
    """

    assert %{
             "data" => %{
               "read" => %{
                 "revision" => revision,
                 "diagnostics" => [
                   %{"code" => "invalid_log_date", "location" => %{"line" => 1, "column" => 1}}
                 ]
               }
             }
           } = execute(ready, query, %{bundle: id})

    input = %{
      bundle: id,
      path: "log.md",
      expectedRevision: revision,
      requestId: "one",
      edits: [%{oldText: "Original", newText: "Next"}]
    }

    assert %{
             "data" => %{
               "edit" => %{
                 "operationId" => op,
                 "revision" => next,
                 "summary" => %{"diagnostics" => [%{"code" => "invalid_log_date"}]}
               }
             }
           } =
             first = execute(ready, @edit, %{input: input})

    assert execute(ready, @edit, %{input: input}) == first

    second = %{
      input
      | requestId: "two",
        expectedRevision: next,
        edits: [%{oldText: "Next", newText: "Final"}]
    }

    assert %{"data" => %{"edit" => %{"committed" => true}}} =
             execute(ready, @edit, %{input: second})

    assert %{"data" => %{"read" => %{"text" => "## Original\n", "revision" => ^revision}}} =
             execute(ready, query, %{bundle: id, revision: revision})

    assert %{
             "data" => %{
               "edit" => %{"operationId" => ^op, "revision" => nil, "freshReadRequired" => true}
             }
           } =
             execute(ready, @edit, %{input: input})
  end

  test "limits expensive queries before execution", %{conn: conn} do
    ready = authorized(conn)
    at_limit = String.pad_trailing("{ bundles { id } }", 65_536)
    assert %{"data" => %{"bundles" => _}} = execute(ready, at_limit)
    assert ready |> post_json(%{query: at_limit <> " "}) |> json_response(400)

    many_tokens = "{ bundles { " <> String.duplicate("id ", 5_001) <> "} }"
    assert %{"errors" => [%{"message" => "Token limit exceeded"}]} = execute(ready, many_tokens)

    selections =
      Enum.map_join(1..50, " ", &"alias#{&1}: read(bundle: \"b\", path: \"p\") { text }")

    assert %{"errors" => errors} = result = execute(ready, "{ #{selections} }")
    refute Map.has_key?(result, "data")
    assert Enum.any?(errors, &String.contains?(&1["message"], "complexity"))
  end

  @tag :external
  test "lists configured IDs, browses ESS and searches projected documents by tag", %{conn: conn} do
    bundle = knowledge_bundle()
    note = "---\ntype: Note\ntitle: A title\ntags: [example]\n---\nneedle"
    assert {:ok, _} = Files.upload(bundle, "dir/note.md", note, "text/markdown")
    assert {:ok, _} = Files.upload(bundle, "top.bin", <<0, 255>>, "application/octet-stream")
    scan(bundle)

    query = """
    query Ignored { bundles { id } }
    query Library($bundle: String!) {
      bundles { id }
      directory(bundle: $bundle, pageSize: 10) { directories files totalEntries page pageSize totalPages snapshot }
      inner: directory(bundle: $bundle, path: "dir") { files }
      search(bundle: $bundle, term: "needle", type: "Note", tag: "example") {
        page total results { path title kind }
      }
    }
    """

    ready = authorized(conn)

    response =
      ready
      |> post_json(%{query: query, variables: %{bundle: bundle}, operationName: "Library"})
      |> json_response(200)

    refute response["errors"]

    assert %{
             "bundles" => [%{"id" => ^bundle}],
             "directory" => %{
               "directories" => ["dir"],
               "files" => ["top.bin"],
               "totalEntries" => 2,
               "page" => 1,
               "pageSize" => 10,
               "totalPages" => 1,
               "snapshot" => snapshot
             },
             "inner" => %{"files" => ["dir/note.md"]},
             "search" => %{
               "page" => 1,
               "total" => 1,
               "results" => [
                 %{"path" => "dir/note.md", "title" => "A title", "kind" => "concept"}
               ]
             }
           } = response["data"]

    assert is_binary(snapshot)
    invalid = execute(ready, "{ directory(bundle: \"#{bundle}\", pageSize: 7) { files } }")
    assert_error(invalid, "invalid_pagination")

    assert_error(
      execute(ready, "{ read(bundle: \"unknown\", path: \"a\") { text } }"),
      "forbidden"
    )
  end

  @tag :external
  test "continues exact reads, edits once and preserves stale and idempotency errors", %{
    conn: conn
  } do
    bundle = knowledge_bundle()
    path = "note 中.md"
    assert {:ok, _} = Files.upload(bundle, path, "old\r\n正文", "text/markdown")
    ready = authorized(conn)

    query = """
    query Read($bundle: String!, $path: String!, $cursor: String, $max: Int) {
      read(bundle: $bundle, path: $path, cursor: $cursor, maxBytes: $max) {
        text revision cursor byteCount truncated diagnostics { code } diagnosticsTruncated diagnosticsOmitted
      }
    }
    """

    args = %{bundle: bundle, path: path}

    assert %{
             "data" => %{
               "read" => %{
                 "text" => "old\r\n",
                 "byteCount" => 5,
                 "truncated" => true,
                 "revision" => revision,
                 "cursor" => cursor,
                 "diagnostics" => [],
                 "diagnosticsTruncated" => false
               }
             }
           } =
             execute(ready, query, Map.put(args, :max, 5))

    assert %{
             "data" => %{
               "read" => %{"text" => "正", "revision" => ^revision, "diagnosticsOmitted" => true}
             }
           } =
             execute(ready, query, Map.put(args, :cursor, cursor))

    assert_error(
      execute(ready, query, Map.merge(args, %{max: 1, cursor: cursor})),
      "invalid_range"
    )

    input =
      Map.merge(args, %{
        expectedRevision: revision,
        requestId: "one",
        edits: [%{oldText: "old", newText: "updated"}]
      })

    assert %{
             "data" => %{
               "edit" => %{
                 "committed" => true,
                 "changed" => true,
                 "revision" => updated,
                 "operationId" => id,
                 "freshReadRequired" => false,
                 "indexState" => "queued",
                 "semanticIndex" => %{"status" => "unavailable"},
                 "summary" => %{
                   "replacementCount" => 1,
                   "beforeBytes" => 11,
                   "afterBytes" => 15,
                   "diagnostics" => [],
                   "diagnosticsTruncated" => false
                 }
               }
             }
           } =
             result =
             execute(ready, @edit, %{input: input})

    assert is_binary(id) and is_binary(updated) and updated != revision
    assert execute(ready, @edit, %{input: input}) == result

    assert_error(
      execute(ready, @edit, %{input: %{input | requestId: "two"}}),
      "revision_conflict"
    )

    different = %{input | edits: [%{oldText: "old", newText: "different"}]}
    assert_error(execute(ready, @edit, %{input: different}), "idempotency_conflict")
    assert {:ok, %{bytes: "updated\r\n正文"}} = Files.download(bundle, path)
  end

  defp assert_error(result, code),
    do: assert(%{"errors" => [%{"extensions" => %{"code" => ^code}}]} = result)

  defp authorized(conn, user \\ user_fixture(), module \\ Guardian, type \\ "access") do
    {:ok, bearer, _} = module.encode_and_sign(user, %{}, token_type: type)
    put_req_header(conn, "authorization", "Bearer " <> bearer)
  end

  defp execute(conn, query, variables \\ %{}) do
    conn |> post_json(%{query: query, variables: variables}) |> json_response(200)
  end

  defp post_json(conn, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(@path, Jason.encode!(body))
  end
end
