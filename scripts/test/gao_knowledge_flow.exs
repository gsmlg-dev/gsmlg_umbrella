# Run with MIX_ENV=test mix run --no-start after migrating an isolated PostgreSQL database.
ExUnit.start()

defmodule GSMLG.GaoKnowledge.RealFlowTest do
  use ExUnit.Case, async: false

  alias ExStorageService.IAM
  alias ExStorageService.Metadata.FilesystemNamespace
  alias ExStorageServiceSdk, as: S3
  alias GSMLG.GaoKnowledge
  alias GSMLG.GaoKnowledge.{Bundle, ExternalIndex, Files, Projections, Reconciler}
  alias GSMLG.GaoKnowledge.State.{Index, Operation}
  alias GSMLG.Repo
  alias GSMLG.Storage.EmbeddedESS.Host

  @actor %{id: "flow-admin"}

  setup_all do
    Logger.configure(level: :warning)

    endpoint = GSMLG.AdminWeb.Endpoint
    config = Application.get_env(:gsmlg_admin_web, endpoint, [])
    secret = Base.encode64(:crypto.strong_rand_bytes(48))
    Application.put_env(:gsmlg_admin_web, endpoint, Keyword.put(config, :secret_key_base, secret))

    root = Path.join(System.tmp_dir!(), "gao-flow-#{Ecto.UUID.generate()}")
    metadata = Path.join(root, "metadata")
    on_exit(fn -> File.rm_rf!(root) end)

    Application.put_all_env(
      concord: [
        data_dir: metadata,
        cluster_enabled: true,
        clustering: false,
        vsr: [
          group_id: :gao_flow_metadata,
          replica_id: node(),
          members: [%{id: node(), endpoint: node()}],
          storage: :file,
          bootstrap: false
        ]
      ],
      ex_storage_service: [
        data_root: root,
        blob_root: Path.join(root, "cas"),
        tmp_root: Path.join(root, "cas/tmp"),
        ra_root: Path.join(root, "ra"),
        metadata_root: metadata,
        instance_config: [auto_start: false, web_enabled: false],
        s3_auth_enabled: true,
        master_key: Base.encode64(:crypto.strong_rand_bytes(32))
      ],
      ex_storage_service_s3: [enabled: false]
    )

    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    host = start_supervised!({Host, %{listener_ip: "127.0.0.1", listener_port: 0}})
    {_, listener, _, _} = List.keyfind(Supervisor.which_children(host), {Gaoxy.HTTP, :http}, 0)
    %{local: {:ok, {_, port}}} = Gaoxy.info(listener, :http)

    {:ok, %{id: user}} = IAM.User.create_user("gao-flow")

    {:ok, %{id: policy}} =
      IAM.Policy.create_policy("gao-flow", IAM.Policy.full_access_statements())

    :ok = IAM.Policy.attach_policy(user, policy)
    {:ok, key} = IAM.AccessKey.create_access_key(user)

    {:ok, client} =
      S3.new(
        endpoint: "http://127.0.0.1:#{port}",
        region: "us-east-1",
        access_key_id: key.access_key_id,
        secret_access_key: key.secret_access_key
      )

    repo = start_supervised!(Repo)
    config = Repo.config()
    assert config[:database] =~ ~r/\Agao_knowledge_[a-z0-9_]+\z/
    assert Process.alive?(repo)
    %{client: client, root: root}
  end

  setup %{root: root, client: client} do
    id = "flow-#{Ecto.UUID.generate()}"
    source = %{id: id, bucket: id, prefix: "docs/"}
    destination = %{id: id <> "-import", bucket: id <> "-import", prefix: ""}

    for bundle <- [source, destination] do
      directories =
        if bundle.prefix == "", do: [], else: [String.trim_trailing(bundle.prefix, "/")]

      assert :ok = FilesystemNamespace.enable(bundle.bucket, directories: directories)
      assert {:ok, _} = S3.call(client, "CreateBucket", %{"Bucket" => bundle.bucket})
    end

    Application.put_env(:gsmlg_gao_knowledge, :settings, %{
      enabled: true,
      bundles: [source, destination],
      data_root: root,
      scan_page_size: 1,
      scan_interval_ms: 60_000,
      semantic_index: false
    })

    %{source: source, destination: destination}
  end

  test "network writes, complete scans, local search and archive round-trip", ctx do
    bytes = "---\r\ntype: Example\r\nx-extra: {nested: preserve}\r\n---\r\ntest corpus 字"
    put(ctx, "concept.md", bytes)
    put(ctx, "concept/image.bin", <<0, 1, 2>>)
    put(ctx, "global.md", "---\ntype: Ref\n---\n![File](/concept/image.bin)")
    put(ctx, ".operator-hidden", "excluded")

    assert {:ok, _} =
             S3.copy_object(ctx.client, ctx.source.bucket, "docs/copy.md", %{
               "CopySource" => %{"Bucket" => ctx.source.bucket, "Key" => "docs/concept.md"}
             })

    assert {:ok, %{"UploadId" => id}} =
             S3.create_multipart_upload(ctx.client, ctx.source.bucket, "docs/upload.bin")

    assert {:ok, part} =
             S3.upload_part(ctx.client, ctx.source.bucket, "docs/upload.bin", id, 1, "multibyte")

    etag = part["ETag"] || List.keyfind(part[:headers], "etag", 0) |> elem(1)

    assert {:ok, _} =
             S3.complete_multipart_upload(ctx.client, ctx.source.bucket, "docs/upload.bin", id, [
               {1, etag}
             ])

    scan(ctx.source.id)

    assert {:ok, [%{path: "concept.md"}, %{path: "copy.md"}]} =
             Projections.search(ctx.source.id, "corpus")

    assert [%{"target_kind" => "asset"}] =
             Projections.links(Projections.file(ctx.source.id, "global.md"))

    assert %{kind: "asset", size: 9} = Projections.file(ctx.source.id, "upload.bin")

    assert {:error, :unsupported_media} =
             GaoKnowledge.read(@actor, args(ctx, "concept/image.bin"))

    assert {:ok, archive} = Files.export_quiesced(ctx.source.id)

    assert {:ok, %{conflicts: [], rejected: [], written: paths}} =
             Files.import_quiesced(ctx.destination.id, archive)

    assert Enum.sort(paths) == ~w(concept.md concept/image.bin copy.md global.md upload.bin)
    assert {:ok, %{bytes: ^bytes}} = Files.download(ctx.destination.id, "concept.md")

    assert {:ok, _} = S3.delete_object(ctx.client, ctx.source.bucket, "docs/concept.md")
    assert {:ok, :more} = Reconciler.step(ctx.source.id, force: true)
    assert Projections.file(ctx.source.id, "concept.md")
    pid = start_supervised!(Reconciler)
    assert :sys.get_state(pid) == nil
    stop_supervised!(Reconciler)
    drain(ctx.source.id)
    refute Projections.file(ctx.source.id, "concept.md")
    assert {:ok, %{bytes: <<0, 1, 2>>}} = Files.download(ctx.source.id, "concept/image.bin")
    assert Projections.file(ctx.source.id, "concept/image.bin")
  end

  test "archive import, admin uploads and copies share the visible namespace", ctx do
    put(ctx, "cover/image.png", "source attachment")
    put(ctx, "other", "new source file")
    assert {:ok, _} = Files.upload(ctx.destination.id, "cover", "existing file", "text/plain")
    assert {:ok, archive} = Files.export_quiesced(ctx.source.id)

    assert {:ok,
            %{
              conflicts: [%{code: :filesystem_collision, path: "cover/image.png"}],
              rejected: [],
              written: ["other"]
            }} = Files.import_quiesced(ctx.destination.id, archive)

    assert {:error, {:filesystem_namespace_conflicts, [_ | _]}} =
             Files.upload(ctx.destination.id, "cover/image.png", "new attachment", "text/plain")

    assert {:error, {:filesystem_namespace_conflicts, [_ | _]}} =
             Files.copy(ctx.destination.id, "other", "cover/image.png")

    assert {:ok, %{bytes: "existing file"}} = Files.download(ctx.destination.id, "cover")
    assert {:error, :not_found} = Files.download(ctx.destination.id, "cover/image.png")
  end

  test "a changed bundle prefix discards old cursors and ignores old refresh keys", ctx do
    put(ctx, "one.md", "old namespace")
    scan(ctx.source.id)
    args = args(ctx, "one.md")
    assert {:ok, %{revision: revision}} = GaoKnowledge.read(@actor, args)

    assert {:ok, receipt} =
             GaoKnowledge.edit(@actor, edit_args(args, revision, "old", "old", "retired"))

    assert {:ok, _} = S3.put_object(ctx.client, ctx.source.bucket, "new/one.md", "new namespace")
    assert {:ok, :more} = Reconciler.step(ctx.source.id, force: true)
    # Keep a known old refresh row outstanding as a second old operation would have done.
    Repo.get!(Operation, receipt["operation_id"])
    |> Ecto.Changeset.change(refresh: true)
    |> Repo.update!()

    settings = Bundle.settings()
    config = %{settings | bundles: [%{ctx.source | prefix: "new/"}, ctx.destination]}
    Application.put_env(:gsmlg_gao_knowledge, :settings, config)

    refute Projections.file(ctx.source.id, "one.md")
    scan(ctx.source.id)
    assert Projections.file(ctx.source.id, "one.md").body == "new namespace"
    assert Repo.get!(Operation, receipt["operation_id"]).result["committed"]
  end

  test "a bucket failure during a paginated pass does not erase existing projections", ctx do
    put(ctx, "one.md", "one")
    put(ctx, "two.md", "two")
    scan(ctx.source.id)
    assert {:ok, :more} = Reconciler.step(ctx.source.id, force: true)

    for key <- ["docs/one.md", "docs/two.md"] do
      assert {:ok, _} = S3.delete_object(ctx.client, ctx.source.bucket, key)
    end

    assert {:ok, _} = S3.call(ctx.client, "DeleteBucket", %{"Bucket" => ctx.source.bucket})
    assert {:error, :bucket_not_found} = Reconciler.step(ctx.source.id)
    assert %{phase: "listing", error: "bucket_not_found"} = Reconciler.status(ctx.source.id)
    assert Projections.file(ctx.source.id, "one.md")
    assert Projections.file(ctx.source.id, "two.md")

    assert {:ok, _} = S3.call(ctx.client, "CreateBucket", %{"Bucket" => ctx.source.bucket})
    put(ctx, "one.md", "recreated")
    scan(ctx.source.id)
    assert Projections.file(ctx.source.id, "one.md").body == "recreated"
    refute Projections.file(ctx.source.id, "two.md")
  end

  test "late external completion and search hits are fenced by the projected revision", ctx do
    parent = self()
    saved_tesla = Application.get_env(:tesla, :adapter)
    saved_search = Application.get_env(:gsmlg_gao_note, :compat_services)
    Application.put_env(:tesla, :adapter, Tesla.Mock)

    Application.put_env(:gsmlg_gao_note, :compat_services, %{
      index_url: "http://unused.test/index",
      search_url: "http://unused.test/search"
    })

    Application.put_env(:gsmlg_gao_knowledge, :settings, %{
      Bundle.settings()
      | semantic_index: true
    })

    on_exit(fn ->
      Application.put_env(:tesla, :adapter, saved_tesla)
      Application.put_env(:gsmlg_gao_note, :compat_services, saved_search)
    end)

    Tesla.Mock.mock_global(fn %{url: "http://unused.test/index", body: bytes} ->
      request = Jason.decode!(bytes)
      note = request["note"]

      if note["content"] == "first" do
        send(parent, {:waiting, self(), note["id"]})

        receive do
          :complete -> :ok
        after
          15_000 -> raise "timed out awaiting stale completion"
        end
      end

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

    put(ctx, "index-me.md", "---\ntype: Example\n---\nfirst")
    worker = Task.async(fn -> Reconciler.step(ctx.source.id, force: true) end)
    assert_receive {:waiting, request, old_id}, 15_000

    put(
      ctx,
      "index-me.md",
      "---\ntype: Example\nx-gsmlg-labels: [{key: code, value: '0010'}]\n---\nsecond"
    )

    drain(ctx.source.id)
    scan(ctx.source.id)
    file = Projections.file(ctx.source.id, "index-me.md")

    assert %{status: "ready", indexed_revision: revision, external_id: new_id} =
             Repo.get!(Index, file.id)

    assert new_id != old_id and revision == file.revision
    send(request, :complete)
    assert {:ok, _} = Task.await(worker, 15_000)
    assert Repo.get!(Index, file.id).external_id == new_id

    Tesla.Mock.mock_global(fn %{url: "http://unused.test/search"} ->
      %Tesla.Env{
        status: 200,
        body: Jason.encode!([%{id: old_id, score: 1.0}, %{id: new_id, score: 0.6}])
      }
    end)

    assert {:ok, [%{path: "index-me.md", score: 0.6}]} =
             ExternalIndex.search(ctx.source.id, "second", 10, "code=0010")
  end

  test "concurrent edits pin reads, enforce idempotency and preserve the durable state in a rebuild",
       ctx do
    put(ctx, "race.md", "---\r\ntype: Example\r\n---\r\nold 字\r\nlast")
    args = args(ctx, "race.md")

    assert {:ok, %{cursor: cursor, revision: revision}} =
             GaoKnowledge.read(@actor, Map.put(args, "line_count", 1))

    assert {:error, :missing_match} =
             GaoKnowledge.edit(@actor, edit_args(args, revision, "missing", "not here", "x"))

    assert {:error, :ambiguous_match} =
             GaoKnowledge.edit(@actor, edit_args(args, revision, "ambiguous", "t", "x"))

    overlapping =
      edit_args(args, revision, "overlap", "old", "x")
      |> Map.update!("edits", &[%{"old_text" => "old 字", "new_text" => "y"} | &1])

    assert {:error, :overlapping_edits} = GaoKnowledge.edit(@actor, overlapping)
    assert {:ok, %{revision: ^revision}} = GaoKnowledge.read(@actor, args)
    refute Repo.get_by(Operation, bundle: ctx.source.id, request_id: "overlap")

    requests = Enum.map(["one", "two"], &edit_args(args, revision, &1, "old", &1))

    results =
      Enum.map(requests, &Task.async(fn -> {&1, GaoKnowledge.edit(@actor, &1)} end))
      |> Task.await_many(60_000)

    assert [{winner, {:ok, receipt}}] =
             Enum.filter(results, fn {_, result} -> match?({:ok, _}, result) end)

    assert Enum.count(results, fn {_, result} -> result == {:error, :revision_conflict} end) == 1
    assert receipt["changed"]
    assert {:ok, retry} = GaoKnowledge.edit(@actor, winner)
    assert retry["operation_id"] == receipt["operation_id"]

    assert {:error, :idempotency_conflict} =
             GaoKnowledge.edit(@actor, %{
               winner
               | "edits" => [%{"old_text" => "x", "new_text" => "y"}]
             })

    assert {:error, :version_unavailable} =
             GaoKnowledge.read(@actor, Map.put(args, "cursor", cursor))

    assert {:error, :forbidden} = GaoKnowledge.read(nil, args)
    assert {:error, :forbidden} = GaoKnowledge.read(@actor, %{args | "bundle" => "other"})
    assert {:error, :invalid_path} = GaoKnowledge.read(@actor, %{args | "path" => "../race.md"})

    assert {:ok, %{revision: head}} = GaoKnowledge.read(@actor, args)
    winner_text = winner["request_id"]

    assert {:ok, %{"changed" => false, "revision" => ^head}} =
             GaoKnowledge.edit(@actor, edit_args(args, head, "noop", winner_text, winner_text))

    scan(ctx.source.id)
    assert Projections.file(ctx.source.id, "race.md")
    assert {:ok, 1} = Reconciler.rebuild(ctx.source.id)
    refute Projections.file(ctx.source.id, "race.md")
    assert Repo.get!(Operation, receipt["operation_id"]).result["committed"]
    scan(ctx.source.id)
    assert Projections.file(ctx.source.id, "race.md").body =~ winner_text
  end

  test "failed PG completion after the real ESS commit recovers the response", ctx do
    put(ctx, "recover.md", "before")
    args = args(ctx, "recover.md")
    assert {:ok, %{revision: original_revision}} = GaoKnowledge.read(@actor, args)
    request = edit_args(args, original_revision, "lose-response", "before", "after")

    Repo.query!("""
    CREATE FUNCTION test_lose_knowledge_receipt() RETURNS trigger AS $$
    BEGIN
      IF NEW.request_id = 'lose-response' AND NEW.result IS NOT NULL THEN
        RAISE EXCEPTION 'injected PG failure after the ESS commit';
      END IF;
      RETURN NEW;
    END; $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER test_lose_knowledge_receipt BEFORE UPDATE ON gao_knowledge_operations
    FOR EACH ROW EXECUTE FUNCTION test_lose_knowledge_receipt()
    """)

    try do
      assert_raise Postgrex.Error, ~r/injected PG failure/, fn ->
        GaoKnowledge.edit(@actor, request)
      end
    after
      Repo.query!("DROP TRIGGER test_lose_knowledge_receipt ON gao_knowledge_operations")
      Repo.query!("DROP FUNCTION test_lose_knowledge_receipt()")
    end

    assert {:ok, %{text: "after", revision: committed_revision}} = GaoKnowledge.read(@actor, args)

    assert Repo.get_by!(Operation, bundle: ctx.source.id, request_id: "lose-response").result ==
             nil

    scan(ctx.source.id)

    assert {:ok, %{"revision" => ^committed_revision, "index_state" => "ready"}} =
             GaoKnowledge.edit(@actor, request)

    assert Projections.file(ctx.source.id, "recover.md").body == "after"
  end

  defp scan(bundle) do
    assert {:ok, _} = Reconciler.step(bundle, force: true)
    drain(bundle)
  end

  defp drain(bundle) do
    assert Enum.reduce_while(1..30, nil, fn _, _ ->
             case Reconciler.step(bundle) do
               {:ok, :idle} -> {:halt, :done}
               {:ok, :more} -> {:cont, nil}
               error -> {:halt, error}
             end
           end) == :done
  end

  defp put(ctx, path, bytes) do
    assert {:ok, _} = S3.put_object(ctx.client, ctx.source.bucket, "docs/" <> path, bytes)
  end

  defp args(ctx, path), do: %{"bundle" => ctx.source.id, "path" => path}

  defp edit_args(args, revision, id, old, new) do
    Map.merge(args, %{
      "expected_revision" => revision,
      "request_id" => id,
      "edits" => [%{"old_text" => old, "new_text" => new}]
    })
  end
end
