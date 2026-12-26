defmodule GSMLG.AdminWeb.GaoKnowledgeSyncNamespaceTest do
  use GSMLG.AdminWeb.ConnCase, async: false

  import GSMLG.AccountsFixtures
  import GSMLG.AdminWeb.GaoKnowledgeFixtures

  alias GSMLG.AdminWeb.Guardian
  alias GSMLG.GaoKnowledge.{Bundle, Files, Reconciler}
  alias GSMLG.Storage.EmbeddedESS

  @moduletag :external

  setup %{conn: conn} do
    id = knowledge_bundle()
    claims = %{"gao_knowledge_bundles" => [id]}

    assert {:ok, bearer, _} =
             Guardian.encode_and_sign(user_fixture(), claims, token_type: "gao_knowledge_sync")

    conn = put_req_header(conn, "authorization", "Bearer " <> bearer)
    %{conn: conn, bundle: id}
  end

  for {old, new} <- [
        {["reports"], "reports/jan.md"},
        {["reports/jan.md", "reports/feb.md"], "reports"},
        {["report.md"], "Report.md"},
        {["Straße/first.md"], "STRASSE/second.md"},
        {["cafe\u0301/old.md"], "café/new.md"}
      ] do
    test "a replica can apply #{inspect(old)} to #{new} one entry at a time", ctx do
      old = unquote(old)
      new = unquote(new)
      for path <- ["a.txt" | old], do: upload(ctx, path)
      scan(ctx.bundle)
      first = request(ctx, "baseline", %{limit: 1})
      refute first["complete"]

      for path <- old, do: assert(:ok = Files.delete(ctx.bundle, path))
      upload(ctx, new)
      assert {:ok, :more} = Reconciler.step(ctx.bundle, force: true)

      # Fresh readers must see a portable tree even before the general absence pass.
      assert paths(request(ctx, "baseline", %{})) == Enum.sort(["a.txt", new])
      frozen = request(ctx, "baseline", %{cursor: first["cursor"]})
      assert frozen["complete"]
      assert Enum.sort(paths(first) ++ paths(frozen)) == Enum.sort(["a.txt" | old])

      {removed, cursor} =
        Enum.map_reduce(old, frozen["cursor"], fn _, cursor ->
          page = request(ctx, "changes", %{cursor: cursor, limit: 1})
          refute page["complete"]
          assert [%{"kind" => "delete", "path" => path}] = page["entries"]
          {path, page["cursor"]}
        end)

      assert Enum.sort(removed) == Enum.sort(old)
      assert {:ok, :idle} = Reconciler.step(ctx.bundle)
      last = request(ctx, "changes", %{cursor: cursor, limit: 1})
      assert last["complete"]
      assert [%{"kind" => "upsert", "path" => ^new}] = last["entries"]
      assert request(ctx, "changes", %{cursor: last["cursor"]})["entries"] == []
    end
  end

  test "an immediate sync commit retires a conflicting file before publishing its child", ctx do
    upload(ctx, "reports")
    scan(ctx.bundle)
    %{"scope" => scope, "cursor" => cursor} = request(ctx, "baseline", %{})
    assert :ok = Files.delete(ctx.bundle, "reports")

    bytes = "abc"

    stage = %{
      scope: scope,
      request_id: "create-child",
      size: byte_size(bytes),
      sha256: Base.encode16(Bundle.hash(bytes), case: :lower)
    }

    %{"key" => key} = request(ctx, "stage", stage)
    {:ok, bundle} = Bundle.capture(ctx.bundle)
    {:ok, generation} = EmbeddedESS.generation(bundle.backend)

    write =
      EmbeddedESS.prepare_create(
        bundle.backend,
        generation,
        key,
        bytes,
        "text/markdown",
        Ecto.UUID.generate()
      )

    assert {:ok, _} = EmbeddedESS.commit(bundle.backend, write)

    commit = Map.merge(stage, %{path: "reports/jan.md", action: "create"})

    assert %{"committed" => true, "operation_id" => operation} =
             receipt = request(ctx, "commit", commit)

    assert request(ctx, "commit", commit) == receipt
    assert paths(request(ctx, "baseline", %{})) == ["reports/jan.md"]
    scan(ctx.bundle)

    assert [
             %{"kind" => "delete", "path" => "reports"},
             %{"kind" => "upsert", "path" => "reports/jan.md", "operation_id" => ^operation}
           ] =
             request(ctx, "changes", %{cursor: cursor})["entries"]
  end

  defp upload(ctx, path),
    do: assert({:ok, _} = Files.upload(ctx.bundle, path, "example", "text/plain"))

  defp paths(page), do: page["entries"] |> Enum.map(& &1["path"]) |> Enum.sort()

  defp request(ctx, action, body) do
    ctx.conn
    |> post("/api/gao_knowledge/sync/v1/#{ctx.bundle}/#{action}", body)
    |> json_response(200)
  end
end
