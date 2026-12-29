# Run with MIX_ENV=test mix run --no-start after migrating an isolated PostgreSQL database.
# Set GAO_BACKUP_ROUNDS=20 to run just the round trip with fresh buckets per test.
# GAO_BACKUP_TRACE=1 records timing and rejection diagnostics without filtering tests.
if System.get_env("GAO_BACKUP_ROUNDS") do
  ExUnit.start(
    seed: 1,
    trace: true,
    exclude: [:test],
    include: [:backup_roundtrip],
    max_failures: 1
  )
else
  ExUnit.start()
end

Code.require_file("support/gao_knowledge_replica.exs", __DIR__)
Code.require_file("support/gao_backup_probe.exs", __DIR__)

defmodule GSMLG.GaoKnowledge.RealFlowTest do
  use ExUnit.Case, async: false

  alias ExStorageService.IAM
  alias ExStorageService.Metadata.FilesystemNamespace
  alias ExStorageServiceSdk, as: S3
  alias GSMLG.GaoKnowledge
  alias GSMLG.GaoKnowledge.BackupProbe
  alias GSMLG.GaoKnowledge.{Bundle, ExternalIndex, Files, Projections, Reconciler, Sync}
  alias GSMLG.GaoKnowledge.State.{Index, Operation, Scan}
  alias GSMLG.Repo
  alias GSMLG.Storage.EmbeddedESS.Host
  alias GSMLG.Storage.S3Client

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

    start_supervised!(GSMLG.GaoKnowledge.DirectoryIndex)
    host = start_supervised!({Host, %{listener_ip: "127.0.0.1", listener_port: 0}})
    {_, listener, _, _} = List.keyfind(Supervisor.which_children(host), {Gaoxy.HTTP, :http}, 0)
    %{local: {:ok, {_, port}}} = Gaoxy.info(listener, :http)

    {:ok, %{id: user}} = IAM.User.create_user("gao-flow")

    {:ok, %{id: policy}} =
      IAM.Policy.create_policy("gao-flow", IAM.Policy.full_access_statements())

    :ok = IAM.Policy.attach_policy(user, policy)

    repo = start_supervised!(Repo)
    config = Repo.config()
    assert config[:database] =~ ~r/\Agao_knowledge_[a-z0-9_]+\z/
    assert Process.alive?(repo)
    %{root: root, user: user, port: port}
  end

  setup %{root: root, user: user, port: port} do
    if System.get_env("GAO_BACKUP_ROUNDS") || System.get_env("GAO_BACKUP_TRACE") do
      handler = BackupProbe.start()
      on_exit(fn -> :telemetry.detach(handler) end)
    end

    # ESS meters per access key. Do not spend another test's request budget.
    {:ok, key} = IAM.AccessKey.create_access_key(user)

    {:ok, client} =
      S3Client.new(
        endpoint: "http://127.0.0.1:#{port}",
        timeout: 20_000,
        transport: BackupProbe.transport(),
        region: "us-east-1",
        access_key_id: key.access_key_id,
        secret_access_key: key.secret_access_key
      )

    id = "flow-#{Ecto.UUID.generate()}"
    source = %{id: id, bucket: id, prefix: "docs/"}
    destination = %{id: id <> "-import", bucket: id <> "-import", prefix: ""}

    for bundle <- [source, destination] do
      directories =
        if bundle.prefix == "", do: [], else: [String.trim_trailing(bundle.prefix, "/")]

      assert :ok = FilesystemNamespace.enable(bundle.bucket, directories: directories)
      assert {:ok, _} = BackupProbe.create_bucket(client, bundle.bucket)
    end

    Application.put_env(:gsmlg_gao_knowledge, :settings, %{
      enabled: true,
      bundles: [source, destination],
      data_root: root,
      scan_page_size: 1,
      scan_interval_ms: 60_000,
      semantic_index: false
    })

    %{client: client, source: source, destination: destination}
  end

  test "temporary uploads stream into a create-only ESS receipt and enforce the size limit",
       ctx do
    id = ctx.source.id
    local = Path.join(ctx.root, "upload-#{Ecto.UUID.generate()}")
    chunk = :binary.copy(<<0, 1, 254, 255>>, 16_384)

    File.open!(local, [:write, :binary], fn io ->
      for _ <- 1..3, do: :ok = IO.binwrite(io, chunk)
    end)

    handler = make_ref()
    event = [:ex_storage_service, :storage, :stage, :write]
    :ok = :telemetry.attach(handler, event, &__MODULE__.observe_upload/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, %{operation_id: operation_id, head_revision: revision} = receipt} =
             Files.upload_file(id, "raw.bin", local, "application/octet-stream")

    for _ <- 1..3, do: assert_received({:staged, 65_536})
    refute_received {:staged, _}
    assert {:ok, bundle} = Bundle.capture(id)

    assert {:ok, ^receipt} =
             GSMLG.Storage.EmbeddedESS.resolve_operation(bundle.backend, operation_id)

    # Change bytes after preflight but before the final chunk.
    Process.put(:alter_upload, local)

    assert {:error, :upload_integrity_failed} =
             Files.upload_file(id, "changed.bin", local, "application/octet-stream")

    assert {:error, :not_found} = Files.download(id, "changed.bin")
    File.write!(local, "replacement")

    assert {:error, :revision_conflict} =
             Files.upload_file(id, "raw.bin", local, "application/octet-stream")

    assert {:ok, %{bytes: original, head_revision: ^revision}} = Files.download(id, "raw.bin")
    assert original == :binary.copy(chunk, 3)

    File.open!(local, [:write, :binary], fn io ->
      :ok = :file.pwrite(io, 33_554_432, <<0>>)
    end)

    assert {:error, :limit_exceeded} =
             Files.upload_file(id, "large.bin", local, "application/octet-stream")

    assert {:error, :not_found} = Files.download(id, "large.bin")
  end

  def observe_upload(_event, %{bytes: bytes}, _metadata, owner) do
    if self() == owner do
      send(owner, {:staged, bytes})

      if path = Process.delete(:alter_upload) do
        File.open!(path, [:read, :write, :binary], &:file.pwrite(&1, 65_536, <<127>>))
      end
    end
  end

  test "tag browsing uses live OKF tags and migrated label names and values", ctx do
    id = ctx.source.id
    put(ctx, "native.md", "---\ntype: Note\ntags: [computer_science, design]\n---\nNative")
    put(ctx, "scalar.md", "---\ntype: Note\ntags: design\n---\nScalar")

    put(
      ctx,
      "imported.md",
      "---\ntype: Note\nx-gsmlg-labels: [{key: computer_science, value: math}]\n---\nImported"
    )

    scan(id)
    search = fn tag -> Projections.search_page(id, %{term: "", type: "", tag: tag}, 1, 10) end

    assert {:ok, %{total: 2, results: [%{path: "imported.md"}, %{path: "native.md"}]}} =
             search.("computer_science")

    assert {:ok, %{total: 1, results: [%{path: "imported.md"}]}} = search.("math")
    assert {:ok, %{total: 2}} = search.("design")
    assert {:ok, %{total: 0}} = search.("Computer_Science")
    assert Projections.tag_names(id) == ["computer_science", "design"]
    assert Projections.tag_names(ctx.destination.id) == []

    :ok = Files.delete(id, "imported.md")
    :ok = Files.delete(id, "native.md")
    scan(id)
    assert {:ok, %{total: 0}} = search.("computer_science")
    assert Projections.tag_names(id) == ["design"]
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

  test "large link projections preserve order and roll back the whole page on a late failure",
       ctx do
    bundle = ctx.source.id
    # 13,108 links would bind 65,540 parameters in one INSERT.
    positions = 0..13_107
    put(ctx, "index.md", Enum.map_join(positions, &"[x](z.md##{&1})\n"))
    put(ctx, "z.md", "next page")

    Repo.query!("""
    CREATE FUNCTION fail_late_link() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'injected link failure';
    END; $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER fail_late_link BEFORE INSERT ON gao_knowledge_links
    FOR EACH ROW WHEN (NEW.position = 13000) EXECUTE FUNCTION fail_late_link()
    """)

    try do
      assert_raise Postgrex.Error, ~r/injected link failure/, fn -> Reconciler.step(bundle) end
    after
      Repo.query!("DROP TRIGGER fail_late_link ON gao_knowledge_links")
      Repo.query!("DROP FUNCTION fail_late_link()")
    end

    assert %{phase: "idle", cursor: nil} = Repo.get!(Scan, bundle)
    refute Projections.file(bundle, "index.md")
    assert {:ok, :more} = Reconciler.step(bundle)
    refute Projections.file(bundle, "z.md")
    drain(bundle)

    assert Projections.file(bundle, "z.md").body == "next page"
    links = Projections.links(Projections.file(bundle, "index.md"))
    assert Enum.map(links, & &1["fragment"]) == Enum.map(positions, &Integer.to_string/1)
  end

  test "a due unchanged scan leaves projections untouched, but a forced scan visits them", ctx do
    bundle = ctx.source.id
    put(ctx, "note.md", "stable")
    scan(bundle)
    original = Projections.file(bundle, "note.md")
    scan_id = Repo.get!(Scan, bundle).scan_id
    assert original.seen_in == scan_id

    assert {:ok, :idle} = due_step(bundle)
    assert Repo.get!(Scan, bundle).scan_id == scan_id
    assert Projections.file(bundle, "note.md") == original

    assert {:ok, :more} = Reconciler.step(bundle, force: true)
    drain(bundle)
    forced_id = Repo.get!(Scan, bundle).scan_id
    refute forced_id == scan_id
    assert Projections.file(bundle, "note.md").seen_in == forced_id
  end

  test "a write behind the listing cursor cannot certify the next scan as unchanged", ctx do
    bundle = ctx.source.id
    put(ctx, "a.md", "before")
    put(ctx, "b.md", "stable")
    assert {:ok, :more} = Reconciler.step(bundle)
    assert Projections.file(bundle, "a.md").body == "before"
    refute Projections.file(bundle, "b.md")

    put(ctx, "a.md", "after")
    drain(bundle)
    assert {:ok, :more} = due_step(bundle)
    drain(bundle)
    assert Projections.file(bundle, "a.md").body == "after"
    assert {:ok, :idle} = due_step(bundle)
  end

  test "a mixed page tracks same-byte S3 rewrites and confirms subsequent deletions", ctx do
    bundle = ctx.source.id
    Application.put_env(:gsmlg_gao_knowledge, :settings, %{Bundle.settings() | scan_page_size: 3})
    for path <- ~w(a.md b.md c.md), do: put(ctx, path, "same")
    scan(bundle)
    original = Projections.file(bundle, "b.md")
    assert {:ok, %{cursor: cursor}} = Sync.request(@actor, bundle, :baseline, %{})

    put(ctx, "b.md", "same")
    assert {:ok, :more} = due_step(bundle)
    scan_id = Repo.get!(Scan, bundle).scan_id
    for path <- ~w(a.md b.md c.md), do: assert(Projections.file(bundle, path).seen_in == scan_id)
    drain(bundle)
    current = Projections.file(bundle, "b.md")
    assert current.digest == original.digest
    refute current.revision == original.revision

    assert {:ok, _} = S3.delete_object(ctx.client, ctx.source.bucket, "docs/a.md")
    assert {:ok, :more} = due_step(bundle)
    assert Projections.file(bundle, "a.md")
    drain(bundle)
    refute Projections.file(bundle, "a.md")

    assert {:ok, %{entries: [rewrite, deletion]}} =
             Sync.request(@actor, bundle, :changes, %{"cursor" => cursor})

    assert %{"kind" => "upsert", "path" => "b.md"} = rewrite
    assert %{"kind" => "delete", "path" => "a.md"} = deletion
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
    assert {:ok, %{cursor: cursor}} = Sync.request(@actor, ctx.source.id, :baseline, %{})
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

    assert {:error, :scope_changed} =
             Sync.request(@actor, ctx.source.id, :changes, %{"cursor" => cursor})

    assert {:error, :sync_not_ready} = Sync.request(@actor, ctx.source.id, :baseline, %{})
    put(ctx, "one.md", "recreated")
    scan(ctx.source.id)
    assert Projections.file(ctx.source.id, "one.md").body == "recreated"
    refute Projections.file(ctx.source.id, "two.md")
  end

  test "late external completion and search hits are fenced by the projected revision", ctx do
    put(ctx, "index-me.md", "---\ntype: Example\n---\nfirst")
    scan(ctx.source.id)
    parent = self()
    saved_tesla = Application.get_env(:tesla, :adapter)
    saved_settings = Bundle.settings()
    Application.put_env(:tesla, :adapter, Tesla.Mock)

    Application.put_env(
      :gsmlg_gao_knowledge,
      :settings,
      Map.merge(saved_settings, %{
        index_url: "http://unused.test/index",
        search_url: "http://unused.test/search",
        semantic_index: true
      })
    )

    on_exit(fn ->
      Application.put_env(:tesla, :adapter, saved_tesla)
      Application.put_env(:gsmlg_gao_knowledge, :settings, saved_settings)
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

    # Enabling the provider must enqueue unchanged files on the next scheduled pass.
    worker = Task.async(fn -> due_step(ctx.source.id) end)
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

  test "first sync pass seeds existing projections and withholds partial inventories", ctx do
    bundle = ctx.source.id
    put(ctx, "one.md", "existing")
    put(ctx, "two.bin", "unreferenced")
    scan(bundle)
    original = Projections.file(bundle, "one.md")
    Repo.query!("DELETE FROM gao_knowledge_changes WHERE bundle = $1", [bundle])
    Repo.query!("UPDATE gao_knowledge_scans SET sync_epoch = NULL WHERE bundle = $1", [bundle])
    assert {:error, :sync_not_ready} = Sync.request(@actor, bundle, :baseline, %{})
    assert {:ok, :more} = Reconciler.step(bundle)
    assert {:error, :sync_not_ready} = Sync.request(@actor, bundle, :baseline, %{})
    drain(bundle)
    assert {:ok, %{entries: files}} = Sync.request(@actor, bundle, :baseline, %{})
    assert Enum.sort(Enum.map(files, & &1["path"])) == ["one.md", "two.bin"]
    assert Projections.file(bundle, "one.md").id == original.id
  end

  test "a retained historical S3 version supplies exact binary bytes and expired cursors fail closed",
       ctx do
    bundle = ctx.source.id
    assert :ok = ExStorageService.Storage.Versioning.set_versioning(ctx.source.bucket, :enabled)
    put(ctx, "space % 字.bin", <<0, 255>>)
    scan(bundle)

    assert {:ok, %{scope: scope, cursor: cursor, entries: [file]}} =
             Sync.request(@actor, bundle, :baseline, %{})

    put(ctx, "space % 字.bin", "new")
    assert {:ok, %{bucket: bucket, key: key, version_id: version}} = download(bundle, scope, file)
    refute version == "null"

    assert {:ok, %{body: <<0, 255>>}} =
             S3.get_object(ctx.client, bucket, key, %{"VersionId" => version})

    assert {:ok, position} = GSMLG.GaoKnowledge.Token.verify(:sync_cursor, cursor)
    assert {:ok, expired} = GSMLG.GaoKnowledge.Token.sign(:sync_cursor, put_elem(position, 3, 0))

    assert {:error, :cursor_expired} =
             Sync.request(@actor, bundle, :changes, %{"cursor" => expired})
  end

  test "offline baseline is frozen across mutations and the pull checkpoint bounds direct S3 and admin edits",
       ctx do
    bundle = ctx.source.id
    put(ctx, "a.md", "original")
    put(ctx, "b.bin", <<0, 1, 255>>)
    put(ctx, ".private", "hidden")
    assert {:error, :sync_not_ready} = Sync.request(@actor, bundle, :baseline, %{})
    scan(bundle)

    assert {:ok, %{entries: [first], complete: false, cursor: page, scope: scope}} =
             Sync.request(@actor, bundle, :baseline, %{"limit" => 1})

    assert first["path"] == "a.md"
    assert {:error, :invalid_cursor} = Sync.request(@actor, bundle, :changes, %{"cursor" => page})

    assert {:error, :scope_changed} =
             Sync.request(%{id: "another"}, bundle, :baseline, %{"cursor" => page})

    put(ctx, "b.bin", "new bytes")
    assert {:ok, _} = Files.upload(bundle, "c.md", "admin", "text/markdown")
    scan(bundle)

    assert {:ok, %{complete: true, entries: [old], cursor: start, scope: ^scope}} =
             Sync.request(@actor, bundle, :baseline, %{"cursor" => page})

    assert old["path"] == "b.bin"
    assert old["size"] == 3
    assert old["sha256"] == digest(<<0, 1, 255>>)
    assert {:error, :version_unavailable} = download(bundle, scope, old)

    assert {:ok, %{bucket: bucket, key: "docs/a.md", version_id: "null"}} =
             download(bundle, scope, first)

    assert {:ok, %{body: "original"}} = S3.get_object(ctx.client, bucket, "docs/a.md")

    assert {:ok, %{complete: false, cursor: next, entries: [changed]}} =
             Sync.request(@actor, bundle, :changes, %{"cursor" => start, "limit" => 1})

    assert changed["path"] == "b.bin"
    assert changed["sha256"] == digest("new bytes")

    assert {:ok, %{revision: rev}} = GaoKnowledge.read(@actor, args(ctx, "a.md"))

    assert {:ok, _} =
             GaoKnowledge.edit(
               @actor,
               edit_args(args(ctx, "a.md"), rev, "via-mcp", "original", "edit")
             )

    assert {:ok, _} = S3.delete_object(ctx.client, bucket, "docs/b.bin")
    assert {:ok, :more} = Reconciler.step(bundle, force: true)

    assert {:ok, %{entries: partial}} =
             Sync.request(@actor, bundle, :changes, %{"cursor" => start})

    refute Enum.any?(partial, &(&1["kind"] == "delete"))
    drain(bundle)

    assert {:ok, %{complete: true, cursor: done, entries: [%{"path" => "c.md"}]}} =
             Sync.request(@actor, bundle, :changes, %{"cursor" => next})

    assert {:ok, %{complete: true, entries: [edit, removed]}} =
             Sync.request(@actor, bundle, :changes, %{"cursor" => done})

    assert edit["path"] == "a.md" and edit["sha256"] == digest("edit")
    assert %{"kind" => "delete", "path" => "b.bin", "operation_id" => _} = removed
    assert {:ok, %{entries: final}} = Sync.request(@actor, bundle, :baseline, %{})
    assert Enum.sort(Enum.map(final, & &1["path"])) == ["a.md", "c.md"]

    assert {:ok, _} = Reconciler.rebuild(bundle)
    assert {:error, :cursor_expired} = Sync.request(@actor, bundle, :changes, %{"cursor" => done})

    assert {:error, :invalid_cursor} =
             Sync.request(@actor, bundle, :changes, %{"cursor" => done <> "x"})
  end

  test "staged binary sync commits reject stale edits, replay deletes, and keep unrelated paths available",
       ctx do
    bundle = ctx.source.id
    peer = %{id: "peer"}
    scan(bundle)
    assert {:ok, %{scope: scope, cursor: start}} = Sync.request(@actor, bundle, :baseline, %{})
    assert {:ok, %{scope: other}} = Sync.request(peer, bundle, :baseline, %{})

    bytes = <<255, 0, 42>>
    create = staged(ctx, @actor, scope, "create", "a.bin", bytes)
    assert {:error, :scope_changed} = Sync.request(peer, bundle, :commit, create)
    assert {:error, :scope_changed} = Sync.request(@actor, ctx.destination.id, :commit, create)

    assert {:error, :invalid_path} =
             Sync.request(@actor, bundle, :commit, %{create | "path" => "../bad"})

    assert {:ok, %{"revision" => original, "committed" => true} = receipt} =
             Sync.request(@actor, bundle, :commit, create)

    assert {:ok, ^receipt} = Sync.request(@actor, bundle, :commit, create)

    assert {:ok, ^receipt} =
             Sync.request(@actor, bundle, :receipt, %{"scope" => scope, "request_id" => "create"})

    assert {:error, :idempotency_conflict} =
             Sync.request(@actor, bundle, :commit, %{create | "path" => "elsewhere"})

    assert {:ok, %{body: ^bytes}} = S3.get_object(ctx.client, ctx.source.bucket, "docs/a.bin")

    duplicate = staged(ctx, peer, other, "duplicate", "a.bin", "conflicting")

    assert {:ok, %{"error" => "revision_conflict", "current" => %{"revision" => ^original}}} =
             Sync.request(peer, bundle, :commit, duplicate)

    edit = staged(ctx, peer, other, "edit", "a.bin", "new", original)

    remove = %{
      "scope" => scope,
      "action" => "delete",
      "expected_revision" => original,
      "path" => "a.bin",
      "request_id" => "delete"
    }

    assert {:ok, %{"committed" => true, "deleted" => true} = deleted} =
             Sync.request(@actor, bundle, :commit, remove)

    assert {:error, :not_found} = Files.download(bundle, "a.bin")
    assert {:ok, _} = Files.upload(bundle, "a.bin", bytes, "application/octet-stream")
    assert {:ok, ^deleted} = Sync.request(@actor, bundle, :commit, remove)

    assert {:ok,
            %{"error" => "revision_conflict", "current" => %{"revision" => recreated}} = conflict} =
             Sync.request(peer, bundle, :commit, edit)

    refute original == recreated

    assert {:ok, %{"error" => "revision_conflict"}} =
             Sync.request(@actor, bundle, :commit, %{remove | "request_id" => "stale-delete"})

    assert {:ok, %{bytes: ^bytes}} = Files.download(bundle, "a.bin")

    replacement = staged(ctx, @actor, scope, "replace", "a.bin", "replacement", recreated)
    assert {:ok, %{"revision" => rev}} = Sync.request(@actor, bundle, :commit, replacement)
    refute rev == recreated
    assert {:ok, ^conflict} = Sync.request(peer, bundle, :commit, edit)

    unrelated = staged(ctx, peer, other, "other", "other.bin", "ok")
    assert {:ok, %{"committed" => true}} = Sync.request(peer, bundle, :commit, unrelated)
    scan(bundle)

    assert {:ok, %{entries: entries}} =
             Sync.request(@actor, bundle, :changes, %{"cursor" => start})

    assert hd(entries)["operation_id"] == receipt["operation_id"]
    assert Enum.any?(entries, &(&1["operation_id"] == deleted["operation_id"]))
    assert List.last(entries)["path"] == "other.bin"
    assert {:ok, %{entries: inventory}} = Sync.request(peer, bundle, :baseline, %{})

    assert Map.new(inventory, &{&1["path"], &1["sha256"]}) ==
             %{"a.bin" => digest("replacement"), "other.bin" => digest("ok")}
  end

  test "an interrupted upload cannot publish and the ESS receipt survives losing PostgreSQL completion",
       ctx do
    bundle = ctx.source.id
    scan(bundle)
    assert {:ok, %{scope: scope, cursor: cursor}} = Sync.request(@actor, bundle, :baseline, %{})
    request = staged(ctx, @actor, scope, "lost-sync-response", "new.md", "right")
    stage = Map.take(request, ~w(scope request_id sha256 size))
    assert {:ok, %{bucket: bucket, key: key}} = Sync.request(@actor, bundle, :stage, stage)
    assert {:ok, _} = S3.put_object(ctx.client, bucket, key, "wrong")
    assert {:error, :staging_mismatch} = Sync.request(@actor, bundle, :commit, request)
    assert {:error, :not_found} = Files.download(bundle, "new.md")
    assert {:ok, _} = S3.put_object(ctx.client, bucket, key, "right")

    lose_sync_receipt(bundle, request)

    assert {:ok, %{bytes: "right", head_revision: first}} = Files.download(bundle, "new.md")
    assert {:ok, _} = S3.delete_object(ctx.client, bucket, key)
    put(ctx, "new.md", "newer direct write")

    assert {:ok, %{"committed" => true} = receipt} =
             Sync.request(@actor, bundle, :receipt, Map.take(request, ~w(scope request_id)))

    assert {:ok, ^receipt} = Sync.request(@actor, bundle, :commit, request)

    assert {:ok, %{head_revision: latest, bytes: "newer direct write"}} =
             Files.download(bundle, "new.md")

    refute first == latest
    scan(bundle)

    assert {:ok, %{entries: [original, newer]}} =
             Sync.request(@actor, bundle, :changes, %{"cursor" => cursor})

    assert original["operation_id"] == receipt["operation_id"]
    assert original["revision"] == receipt["revision"]
    assert newer["sha256"] == digest("newer direct write")
  end

  test "a second client sees both commits even if the first receipt is recovered last", ctx do
    bundle = ctx.source.id
    peer = %{id: "peer"}
    scan(bundle)
    {:ok, %{scope: scope}} = Sync.request(@actor, bundle, :baseline, %{})
    {:ok, %{scope: other, cursor: checkpoint}} = Sync.request(peer, bundle, :baseline, %{})
    first = staged(ctx, @actor, scope, "first", "recover.bin", "one")
    lose_sync_receipt(bundle, first)
    second = staged(ctx, peer, other, "second", "recover.bin", "two")

    assert {:ok, %{"error" => "revision_conflict", "current" => %{"revision" => current}}} =
             Sync.request(peer, bundle, :commit, second)

    updated = staged(ctx, peer, other, "replace", "recover.bin", "two", current)

    assert {:ok, %{"committed" => true, "operation_id" => b}} =
             Sync.request(peer, bundle, :commit, updated)

    assert {:ok, %{"committed" => true, "operation_id" => a}} =
             Sync.request(@actor, bundle, :receipt, Map.take(first, ~w(scope request_id)))

    scan(bundle)

    assert {:ok, %{entries: [%{"operation_id" => ^a} = original], complete: false, cursor: next}} =
             Sync.request(peer, bundle, :changes, %{"cursor" => checkpoint, "limit" => 1})

    assert original["sha256"] == digest("one")

    assert {:ok, %{entries: [%{"operation_id" => ^b} = latest], complete: true}} =
             Sync.request(peer, bundle, :changes, %{"cursor" => next})

    assert latest["sha256"] == digest("two")
    assert {:ok, %{entries: [^latest]}} = Sync.request(peer, bundle, :baseline, %{})
  end

  test "a lost create receipt precedes a replacement at a conflicting path", ctx do
    bundle = ctx.source.id
    scan(bundle)
    {:ok, %{scope: scope, cursor: checkpoint}} = Sync.request(@actor, bundle, :baseline, %{})
    first = staged(ctx, @actor, scope, "create-file", "reports", "one")
    lose_sync_receipt(bundle, first)
    assert :ok = Files.delete(bundle, "reports")
    second = staged(ctx, @actor, scope, "create-child", "reports/two", "two")

    assert {:ok, %{"operation_id" => child}} = Sync.request(@actor, bundle, :commit, second)

    assert {:ok, %{"operation_id" => parent}} =
             Sync.request(@actor, bundle, :receipt, Map.take(first, ~w(scope request_id)))

    scan(bundle)

    assert {:ok,
            %{
              complete: true,
              entries: [
                %{"path" => "reports", "kind" => "upsert", "operation_id" => ^parent},
                %{"path" => "reports", "kind" => "delete"},
                %{"path" => "reports/two", "kind" => "upsert", "operation_id" => ^child}
              ]
            }} = Sync.request(@actor, bundle, :changes, %{"cursor" => checkpoint})
  end

  for restore <- [:s3, :sync] do
    test "a lost child receipt survives the parent file being restored via #{restore}", ctx do
      bundle = ctx.source.id
      put(ctx, "reports", "before")
      scan(bundle)
      {:ok, %{scope: scope, cursor: checkpoint}} = Sync.request(@actor, bundle, :baseline, %{})
      assert :ok = Files.delete(bundle, "reports")
      first = staged(ctx, @actor, scope, "create-child", "reports/two", "two")
      lose_sync_receipt(bundle, first)
      assert :ok = Files.delete(bundle, "reports/two")

      case unquote(restore) do
        :s3 ->
          put(ctx, "reports", "after")

        :sync ->
          request = staged(ctx, @actor, scope, "restore-parent", "reports", "after")
          assert {:ok, %{"committed" => true}} = Sync.request(@actor, bundle, :commit, request)
      end

      receipt = Map.take(first, ~w(scope request_id))

      assert {:ok, %{"committed" => true, "operation_id" => child} = original} =
               Sync.request(@actor, bundle, :receipt, receipt)

      scan(bundle)
      assert {:ok, ^original} = Sync.request(@actor, bundle, :receipt, receipt)

      assert {:ok,
              %{
                entries: [
                  %{"path" => "reports", "kind" => "delete"},
                  %{"path" => "reports/two", "kind" => "upsert", "operation_id" => ^child},
                  %{"path" => "reports/two", "kind" => "delete"},
                  %{"path" => "reports", "kind" => "upsert"} = latest
                ]
              }} = Sync.request(@actor, bundle, :changes, %{"cursor" => checkpoint})

      assert latest["sha256"] == digest("after")
      assert {:ok, %{entries: [^latest]}} = Sync.request(@actor, bundle, :baseline, %{})
    end
  end

  test "a later delete marker cannot skip a lost receipt between two child creations", ctx do
    bundle = ctx.source.id
    assert :ok = ExStorageService.Storage.Versioning.set_versioning(ctx.source.bucket, :enabled)
    put(ctx, "reports", "before")
    scan(bundle)
    {:ok, %{scope: scope, cursor: checkpoint}} = Sync.request(@actor, bundle, :baseline, %{})

    assert :ok = Files.delete(bundle, "reports")
    first = staged(ctx, @actor, scope, "first-child", "reports/two", "first")
    lose_sync_receipt(bundle, first)
    assert :ok = Files.delete(bundle, "reports/two")
    second = staged(ctx, @actor, scope, "restore-parent", "reports", "middle")
    lose_sync_receipt(bundle, second)
    assert :ok = Files.delete(bundle, "reports")
    third = staged(ctx, @actor, scope, "last-child", "reports/two", "last")

    assert {:ok, %{"committed" => true, "operation_id" => last}} =
             Sync.request(@actor, bundle, :commit, third)

    pull = fn cursor -> Sync.request(@actor, bundle, :changes, %{"cursor" => cursor}) end
    assert {:ok, %{entries: entries, complete: true, cursor: next}} = pull.(checkpoint)

    [child, parent] =
      for request <- [first, second] do
        assert {:ok, %{"committed" => true, "operation_id" => id}} =
                 Sync.request(@actor, bundle, :receipt, Map.take(request, ~w(scope request_id)))

        id
      end

    assert [
             %{"path" => "reports", "kind" => "delete"},
             %{"path" => "reports/two", "kind" => "upsert", "operation_id" => ^child},
             %{"path" => "reports/two", "kind" => "delete"},
             %{"path" => "reports", "kind" => "upsert", "operation_id" => ^parent},
             %{"path" => "reports", "kind" => "delete"},
             %{"path" => "reports/two", "kind" => "upsert", "operation_id" => ^last} = latest
           ] = entries

    assert length(Enum.uniq_by(entries, & &1["operation_id"])) == 6
    scan(bundle)
    assert {:ok, %{entries: []}} = pull.(next)
    assert {:ok, %{entries: [^latest]}} = Sync.request(@actor, bundle, :baseline, %{})
  end

  test "a lost delete receipt precedes a recreation with the same bytes", ctx do
    bundle = ctx.source.id
    peer = %{id: "peer"}
    put(ctx, "item.bin", "same")
    scan(bundle)
    {:ok, %{scope: scope, entries: [file]}} = Sync.request(@actor, bundle, :baseline, %{})
    {:ok, %{scope: other, cursor: cursor}} = Sync.request(peer, bundle, :baseline, %{})

    request = %{
      "scope" => scope,
      "action" => "delete",
      "path" => "item.bin",
      "expected_revision" => file["revision"],
      "request_id" => "lost-delete"
    }

    lose_sync_receipt(bundle, request)
    assert {:error, :not_found} = Files.download(bundle, "item.bin")
    replacement = staged(ctx, peer, other, "recreate", "item.bin", "same")

    assert {:ok, %{"committed" => true, "operation_id" => created}} =
             Sync.request(peer, bundle, :commit, replacement)

    assert {:ok, %{"deleted" => true, "operation_id" => removed}} =
             Sync.request(@actor, bundle, :receipt, Map.take(request, ~w(scope request_id)))

    scan(bundle)

    assert {:ok,
            %{
              entries: [
                %{"kind" => "delete", "operation_id" => ^removed},
                %{"kind" => "upsert", "operation_id" => ^created} = latest
              ]
            }} =
             Sync.request(peer, bundle, :changes, %{"cursor" => cursor})

    assert latest["sha256"] == file["sha256"]
    refute latest["revision"] == file["revision"]
    assert {:error, :version_unavailable} = download(bundle, scope, file)
  end

  test "a retained null version is distinguished from an earlier write of identical bytes", ctx do
    bundle = ctx.source.id
    put(ctx, "one.bin", "before")
    scan(bundle)
    assert {:ok, %{entries: [old]}} = Sync.request(@actor, bundle, :baseline, %{})
    put(ctx, "one.bin", "before")
    scan(bundle)
    assert {:ok, %{scope: scope, entries: [file]}} = Sync.request(@actor, bundle, :baseline, %{})
    assert :ok = ExStorageService.Storage.Versioning.set_versioning(ctx.source.bucket, :enabled)
    put(ctx, "one.bin", "after")
    assert {:error, :version_unavailable} = download(bundle, scope, old)
    assert {:ok, %{bucket: bucket, key: key, version_id: "null"}} = download(bundle, scope, file)

    assert {:ok, %{body: "before"}} =
             S3.get_object(ctx.client, bucket, key, %{"VersionId" => "null"})
  end

  test "deleting an unscanned S3 revision journals the exact receipt and a rewound journal rejects old cursors",
       ctx do
    bundle = ctx.source.id
    put(ctx, "item.bin", "first")
    scan(bundle)

    assert {:ok, %{scope: scope, cursor: cursor, entries: [file]}} =
             Sync.request(@actor, bundle, :baseline, %{})

    put(ctx, "item.bin", "second")

    stale = %{
      "scope" => scope,
      "action" => "delete",
      "path" => "item.bin",
      "expected_revision" => file["revision"],
      "request_id" => "stale"
    }

    assert {:ok, %{"error" => "revision_conflict", "current" => %{"revision" => latest}}} =
             Sync.request(@actor, bundle, :commit, stale)

    fresh = %{stale | "expected_revision" => latest, "request_id" => "fresh"}
    assert {:ok, %{"operation_id" => id}} = Sync.request(@actor, bundle, :commit, fresh)
    scan(bundle)

    assert {:ok, %{entries: [%{"kind" => "delete", "operation_id" => ^id}], cursor: done}} =
             Sync.request(@actor, bundle, :changes, %{"cursor" => cursor})

    assert {:ok, %{entries: []}} = Sync.request(@actor, bundle, :baseline, %{})

    # Simulate restoring an earlier journal without changing the scan epoch.
    Repo.query!("DELETE FROM gao_knowledge_changes WHERE bundle = $1 AND operation_id = $2", [
      bundle,
      id
    ])

    assert {:error, :cursor_expired} = Sync.request(@actor, bundle, :changes, %{"cursor" => done})
  end

  @tag timeout: 120_000
  test "two independent HTTP/S3 clients converge after offline edits, retries, conflict and deletion",
       ctx do
    alias GSMLG.GaoKnowledge.{SyncTestRouter, TestReplica}
    for app <- [:guardian, :phoenix, :inets], do: Application.ensure_all_started(app)

    listener =
      start_supervised!({Gaoxy.HTTP, plug: {SyncTestRouter, []}, ip: {127, 0, 0, 1}, port: 0})

    %{local: {:ok, {_, port}}} = Gaoxy.info(listener, :http)
    :ok = ExStorageService.Storage.Versioning.set_versioning(ctx.source.bucket, :enabled)
    put(ctx, "index.md", "start")
    put(ctx, "index/第一张.bin", <<0, 1, 255>>)
    put(ctx, ".private", "hidden")
    scan(ctx.source.id)
    [a, b] = for _ <- 1..2, do: TestReplica.new(ctx, port)
    [a, b] = pull_both(a, b)
    refute a.scope == b.scope
    refute a.root == b.root
    assert TestReplica.contents(a) == %{"index.md" => "start", "index/第一张.bin" => <<0, 1, 255>>}

    old = b.cursor
    offline = TestReplica.prepare(b, "index.md", "B's draft")
    TestReplica.push(a, TestReplica.prepare(a, "index.md", "A's edit"))
    TestReplica.push(a, TestReplica.prepare(a, "new.bin", <<255, 0, 1>>))
    assert {409, %{"error" => "revision_conflict"}} = TestReplica.post(b, :commit, offline)
    assert b.cursor == old
    assert TestReplica.contents(b)["index.md"] == "start"
    TestReplica.push(b, TestReplica.prepare(b, "from-b.md", "independent"))

    # Drop a partial pull, then retry from the last durable checkpoint.
    pull = %{"cursor" => old, "limit" => 1}

    assert {200, %{"complete" => false, "entries" => [first]}} =
             TestReplica.post(b, :changes, pull)

    assert {200, %{"complete" => false, "entries" => [^first]}} =
             TestReplica.post(b, :changes, pull)

    assert first["path"] == "index.md"
    assert TestReplica.contents(b)["index/第一张.bin"] == <<0, 1, 255>>

    [a, b] = pull_both(a, b)
    assert TestReplica.contents(a)["index.md"] == "A's edit"
    assert TestReplica.contents(a)["from-b.md"] == "independent"
    assert TestReplica.contents(b)["new.bin"] == <<255, 0, 1>>

    TestReplica.push(b, TestReplica.prepare(b, "index.md", "merged A and B"))
    TestReplica.push(a, TestReplica.prepare(a, "index/第一张.bin", nil))
    [a, b] = pull_both(a, b)

    assert TestReplica.contents(b) == %{
             "index.md" => "merged A and B",
             "new.bin" => <<255, 0, 1>>,
             "from-b.md" => "independent"
           }

    refute File.exists?(Path.join(b.root, "index/第一张.bin"))
    scan(ctx.source.id)

    # Exercise both directions of a file/directory transition on real local
    # paths, with only one entry per change page.
    assert :ok = Files.delete(ctx.source.id, "new.bin")
    put(ctx, "new.bin/nested/file.txt", "nested")
    scan(ctx.source.id)
    [a, b] = pull_both(a, b)
    assert TestReplica.contents(a)["new.bin/nested/file.txt"] == "nested"
    assert :ok = Files.delete(ctx.source.id, "new.bin/nested/file.txt")
    put(ctx, "new.bin", "back")
    scan(ctx.source.id)
    [a, b] = pull_both(a, b)
    assert TestReplica.contents(a)["new.bin"] == "back"

    baseline = ctx |> TestReplica.new(port) |> TestReplica.pull()

    for replica <- [a, b] do
      assert replica.entries == baseline.entries
      assert TestReplica.contents(replica) == TestReplica.contents(baseline)

      assert {200, %{"complete" => true, "entries" => []}} =
               TestReplica.post(replica, :changes, %{"cursor" => replica.cursor})
    end
  end

  defp pull_both(a, b) do
    [a, b] =
      [a, b]
      |> Enum.map(fn r -> Task.async(fn -> GSMLG.GaoKnowledge.TestReplica.pull(r) end) end)
      |> Task.await_many(60_000)

    assert a.entries == b.entries

    assert GSMLG.GaoKnowledge.TestReplica.contents(a) ==
             GSMLG.GaoKnowledge.TestReplica.contents(b)

    [a, b]
  end

  test "two authenticated replicas race a replacement and deletion while a signed S3 client is restricted to staging",
       ctx do
    bundle = ctx.source.id
    bucket = ctx.source.bucket
    put(ctx, "race.bin", "initial")
    scan(bundle)
    {:ok, _} = Application.ensure_all_started(:guardian)
    {:ok, _} = Application.ensure_all_started(:phoenix)

    [writer, remover] =
      for name <- ["writer", "remover"] do
        name = name <> "-" <> Ecto.UUID.generate()
        user = GSMLG.AccountsFixtures.user_fixture(%{username: name, email: name <> "@test"})
        claims = %{"gao_knowledge_bundles" => [bundle]}

        {:ok, bearer, _} =
          GSMLG.AdminWeb.Guardian.encode_and_sign(user, claims, token_type: "gao_knowledge_sync")

        {200, %{"scope" => scope, "entries" => [%{"revision" => revision}]}} =
          sync_http(bearer, bundle, :baseline, %{})

        %{bearer: bearer, scope: scope, revision: revision}
      end

    assert writer.revision == remover.revision

    stage = %{
      "scope" => writer.scope,
      "request_id" => "write",
      "sha256" => digest("changed"),
      "size" => 7
    }

    assert {200, %{"key" => key, "bucket" => ^bucket}} =
             sync_http(writer.bearer, bundle, :stage, stage)

    assert {403, _} = sync_http(writer.bearer, ctx.destination.id, :baseline, %{})
    assert {409, %{"error" => "scope_changed"}} = sync_http(remover.bearer, bundle, :stage, stage)

    assert {400, %{"error" => "invalid_input"}} =
             sync_http(writer.bearer, bundle, :baseline, %{"limit" => 0})

    {:ok, %{id: user}} = IAM.User.create_user("sync-writer")

    statements = [
      %{
        effect: :allow,
        actions: ["s3:GetObject", "s3:GetObjectVersion"],
        resources: ["arn:aws:s3:::#{bucket}/docs/*"]
      },
      %{
        effect: :allow,
        actions: ["s3:PutObject"],
        resources: ["arn:aws:s3:::#{bucket}/#{Path.dirname(key)}/*"]
      }
    ]

    {:ok, %{id: policy}} = IAM.Policy.create_policy("sync-writer", statements)
    :ok = IAM.Policy.attach_policy(user, policy)
    {:ok, credentials} = IAM.AccessKey.create_access_key(user)

    client = %{
      ctx.client
      | access_key_id: credentials.access_key_id,
        secret_access_key: credentials.secret_access_key
    }

    assert {:error, %{http_status: 403}} =
             S3.put_object(client, bucket, "docs/race.bin", "bypass")

    assert {:ok, _} = S3.put_object(client, bucket, key, "changed")
    read = %{"scope" => writer.scope, "path" => "race.bin", "revision" => writer.revision}

    assert {200, %{"key" => object, "version_id" => version}} =
             sync_http(writer.bearer, bundle, :download, read)

    assert {:ok, %{body: "initial"}} =
             S3.get_object(client, bucket, object, %{"VersionId" => version})

    replace =
      Map.merge(stage, %{
        "action" => "replace",
        "path" => "race.bin",
        "expected_revision" => writer.revision
      })

    delete = %{
      "action" => "delete",
      "scope" => remover.scope,
      "path" => "race.bin",
      "expected_revision" => remover.revision,
      "request_id" => "remove"
    }

    results =
      for {replica, request} <- [{writer, replace}, {remover, delete}] do
        Task.async(fn ->
          result = sync_http(replica.bearer, bundle, :commit, request)

          assert ^result =
                   sync_http(
                     replica.bearer,
                     bundle,
                     :receipt,
                     Map.take(request, ~w(scope request_id))
                   )

          result
        end)
      end
      |> Task.await_many(60_000)

    assert [{200, %{"committed" => true} = winner}, {409, %{"error" => "revision_conflict"}}] =
             Enum.sort(results)

    if winner["deleted"] do
      assert {:error, :not_found} = Files.download(bundle, "race.bin")
    else
      assert {:ok, %{bytes: "changed"}} = Files.download(bundle, "race.bin")
    end
  end

  test "Finder actions preflight a whole selection and never move a supporting folder implicitly",
       ctx do
    alias GSMLG.GaoKnowledge.FileActions
    id = ctx.source.id
    put(ctx, "index.md", "guide")
    put(ctx, "index/picture.png", "image")
    put(ctx, "index/.hidden", "private")
    put(ctx, "other.md", "other")
    put(ctx, "dest/other.md", "conflict")
    assert {:ok, %{snapshot: original}} = Files.directory_page(id)

    assert {:error, :destination_exists} =
             FileActions.run(id, original, ["index.md", "other.md"], {:move, "dest"})

    assert {:error, :not_found} = Files.download(id, "dest/index.md")

    assert {:error, :invalid_path} =
             FileActions.run(id, original, ["index"], {:move, "index/child"})

    assert {:error, :invalid_path} =
             FileActions.run(id, original, ["index"], {:rename, "../escape"})

    assert {:ok, %{changed: 1, failed: []}} =
             FileActions.run(id, original, ["index.md"], {:rename, "new.md"})

    assert {:ok, %{bytes: "guide"}} = Files.download(id, "new.md")
    assert {:error, :not_found} = Files.download(id, "index.md")
    assert {:ok, %{bytes: "image"}} = Files.download(id, "index/picture.png")
    assert {:error, :directory_changed} = FileActions.run(id, original, ["other.md"], :delete)

    assert {:ok, %{snapshot: second}} = Files.directory_page(id)

    assert {:ok, %{changed: 2, failed: []}} =
             FileActions.run(id, second, ["index", "new.md"], {:move, "new folder"})

    assert {:ok, %{bytes: "image"}} = Files.download(id, "new folder/index/picture.png")

    assert {:ok, %{body: "private"}} =
             S3.get_object(ctx.client, ctx.source.bucket, "docs/index/.hidden")

    assert {:ok, %{snapshot: third}} = Files.directory_page(id, "new folder")

    assert {:ok, %{changed: 2, failed: []}} =
             FileActions.run(id, third, ["new folder/index", "new folder/new.md"], {:copy, ""})

    assert {:ok, %{snapshot: fourth}} = Files.directory_page(id)
    assert {:ok, %{changed: 2, failed: []}} = FileActions.run(id, fourth, ["new folder"], :delete)
    assert {:error, :not_found} = Files.download(id, "new folder/new.md")
    assert {:ok, %{bytes: "guide"}} = Files.download(id, "new.md")
    assert {:ok, %{bytes: "image"}} = Files.download(id, "index/picture.png")
  end

  test "explicit versioning retains the old null head and restores it as a new guarded version",
       ctx do
    alias GSMLG.GaoKnowledge.History
    id = ctx.source.id
    put(ctx, "doc.md", "before")
    assert {:ok, %{state: :disabled, snapshot: snapshot}} = History.list(id, "doc.md")
    assert :ok = History.enable(id, snapshot)
    put(ctx, "doc.md", "after")
    assert {:ok, %{state: :enabled, versions: versions}} = History.list(id, "doc.md")
    assert length(versions) == 2
    old = Enum.find(versions, &(&1.version_id == "null"))
    refute old.current?
    assert {:ok, %{version_id: version}} = History.restore(id, "doc.md", old.token)
    refute version in ["null", hd(versions).version_id]
    assert {:ok, %{bytes: "before"}} = Files.download(id, "doc.md")
    assert {:ok, %{versions: all}} = History.list(id, "doc.md")
    assert length(all) == 3
    put(ctx, "doc.md", "concurrent")
    assert {:error, :revision_conflict} = History.restore(id, "doc.md", old.token)
    assert {:error, :revision_conflict} = History.restore(id, "other.md", old.token)
    assert {:ok, %{bytes: "concurrent"}} = Files.download(id, "doc.md")
  end

  for round <- 1..BackupProbe.rounds() do
    @tag :backup_roundtrip
    test "S3 backups round-trip a prefixed library including multi-part bytes and portable metadata (#{round})",
         ctx do
      backup_round_trip(ctx)
    end
  end

  defp backup_round_trip(ctx) do
    alias GSMLG.GaoKnowledge.Backup
    store = backup_store(ctx)
    BackupProbe.stage(:source)
    body = "---\r\ntype: Note\r\ntags: [保留]\r\n---\r\n[asset](index/100%25.bin)"
    large = :binary.copy(<<0, 1, 254, 255>>, 2_300_000) <> "last"
    put(ctx, "index.md", "# Catalog")
    put(ctx, "note % 中.md", body)
    put(ctx, "empty", "")
    put(ctx, ".private", "not visible")

    assert {:ok, _} =
             BackupProbe.seed_object(
               ctx.client,
               ctx.source.bucket,
               "docs/index/100%.bin",
               large,
               %{
                 "ContentType" => "application/x-knowledge",
                 "Metadata" => %{"label" => "portable"},
                 "Tagging" => "category=manual&stage=final",
                 "CacheControl" => "no-cache"
               }
             )

    assert {:ok, _} = S3.put_object(ctx.client, ctx.source.bucket, "outside", "not in prefix")

    BackupProbe.stage(:export)
    assert {:ok, %{id: id, files: 4, bytes: size}} = Backup.export(ctx.source.id, store)
    assert size == byte_size(body) + byte_size(large) + 9
    progress = fn n, total -> send(self(), {:verified, n, total}) end
    BackupProbe.stage(:verify)
    assert {:ok, %{id: ^id, files: 4}} = Backup.verify(store, id, progress)
    for n <- 0..4, do: assert_receive({:verified, ^n, 4})
    BackupProbe.stage(:restore)
    assert {:ok, %{written: 4, reused: 0}} = Backup.restore(ctx.destination.id, store, id)
    assert {:ok, %{written: 0, reused: 4}} = Backup.restore(ctx.destination.id, store, id)
    assert :ok = Files.delete(ctx.destination.id, "index.md")
    assert {:ok, _} = Files.upload(ctx.destination.id, "extra", "kept", "text/plain")
    assert {:error, :destination_conflict} = Backup.restore(ctx.destination.id, store, id)
    assert {:error, :not_found} = Files.download(ctx.destination.id, "index.md")
    assert {:ok, %{bytes: "kept"}} = Files.download(ctx.destination.id, "extra")
    assert :ok = Files.delete(ctx.destination.id, "extra")
    assert {:ok, %{written: 1, reused: 3}} = Backup.restore(ctx.destination.id, store, id)
    assert {:ok, %{bytes: "# Catalog"}} = Files.download(ctx.destination.id, "index.md")
    assert {:ok, %{bytes: ^body}} = Files.download(ctx.destination.id, "note % 中.md")
    assert {:ok, %{bytes: "", size: 0}} = Files.download(ctx.destination.id, "empty")

    assert {:ok,
            %{
              bytes: ^large,
              metadata: %{"label" => "portable"},
              content_type: "application/x-knowledge",
              attributes: %{
                system_headers: [{"cache-control", "no-cache"}],
                tags: %{"category" => "manual", "stage" => "final"}
              }
            }} =
             Files.download(ctx.destination.id, "index/100%.bin")

    assert {:ok, %{"Contents" => objects}} =
             S3.list_objects_v2(ctx.client, ctx.destination.bucket)

    assert length(objects) == 4

    put(ctx, "note % 中.md", "second")
    BackupProbe.stage(:export)
    assert {:ok, %{id: next}} = Backup.export(ctx.source.id, store)
    refute next == id
    BackupProbe.stage(:verify)
    assert {:ok, %{id: ^id}} = Backup.verify(store, id)
    assert {:ok, ids} = Backup.list(store)
    assert Enum.sort(ids) == Enum.sort([id, next])
    BackupProbe.stage(:restore)
    assert {:error, :destination_conflict} = Backup.restore(ctx.destination.id, store, next)
    assert {:ok, %{bytes: ^body}} = Files.download(ctx.destination.id, "note % 中.md")
    BackupProbe.stage(:done)
  end

  test "independent S3 snapshots can publish concurrently and share the same verified block",
       ctx do
    alias GSMLG.GaoKnowledge.Backup
    store = backup_store(ctx)
    bytes = "the same bytes in two bundles"
    put(ctx, "first.md", bytes)
    assert {:ok, _} = Files.upload(ctx.destination.id, "other.md", bytes, "text/markdown")
    parent = self()

    jobs =
      for id <- [ctx.source.id, ctx.destination.id] do
        Task.async(fn ->
          Backup.export(id, store, fn
            0, 1 ->
              send(parent, {:ready, self()})
              assert_receive :start, 10_000

            1, 1 ->
              :ok
          end)
        end)
      end

    for %{pid: pid} <- jobs, do: assert_receive({:ready, ^pid}, 10_000)
    for %{pid: pid} <- jobs, do: send(pid, :start)

    reports =
      for job <- jobs do
        assert {:ok, report} = Task.await(job, 30_000)
        assert {:ok, ^report} = Backup.verify(store, report.id)
        report
      end

    assert Enum.map(reports, & &1.bundle) == [ctx.source.id, ctx.destination.id]
    assert {:ok, ids} = Backup.list(store)
    assert Enum.sort(ids) == Enum.sort(Enum.map(reports, & &1.id))
    assert {:ok, %{"Contents" => objects}} = S3.list_objects_v2(ctx.client, store.bucket)
    assert length(objects) == 3
    key = store.prefix <> "/v1/blocks/" <> digest(bytes)
    assert {:ok, %{body: ^bytes}} = S3.get_object(ctx.client, store.bucket, key)
  end

  test "a damaged S3 block fails before creating any file and cannot be silently overwritten",
       ctx do
    alias GSMLG.GaoKnowledge.Backup
    store = backup_store(ctx)
    put(ctx, "first.md", "keep")
    put(ctx, "last.md", "good")

    assert {:error, :backup_bucket_conflict} =
             Backup.export(ctx.source.id, %{store | bucket: ctx.source.bucket})

    assert {:ok, %{id: id}} = Backup.export(ctx.source.id, store)
    assert {:error, :invalid_backup_id} = Backup.verify(store, "../other")
    key = store.prefix <> "/v1/blocks/" <> digest("good")
    assert {:ok, _} = S3.put_object(ctx.client, store.bucket, key, "evil")
    progress = fn n, total -> send(self(), {:verified, n, total}) end
    assert {:error, :checksum_mismatch} = Backup.verify(store, id, progress)
    assert_received {:verified, 0, 2}
    assert_received {:verified, 1, 2}
    refute_received {:verified, 2, 2}
    assert {:error, :checksum_mismatch} = Backup.restore(ctx.destination.id, store, id)
    assert {:error, :not_found} = Files.download(ctx.destination.id, "first.md")
    assert {:error, :checksum_mismatch} = Backup.export(ctx.source.id, store)
    assert {:ok, [^id]} = Backup.list(store)
    assert {:ok, %{body: "evil"}} = S3.get_object(ctx.client, store.bucket, key)

    assert {:ok, _} =
             S3.put_object(
               ctx.client,
               store.bucket,
               store.prefix <> "/v1/manifests/" <> id <> ".json",
               "{}"
             )

    assert {:error, :checksum_mismatch} = Backup.verify(store, id)
  end

  test "an interrupted or changing source cannot publish a completed S3 snapshot", ctx do
    alias GSMLG.GaoKnowledge.Backup
    store = backup_store(ctx)
    put(ctx, "one.md", "before")
    put(ctx, "two.md", "constant")

    assert {:error, :source_changed} =
             Backup.export(ctx.source.id, store, fn
               1, 2 -> put(ctx, "one.md", "after")
               _, _ -> :ok
             end)

    assert {:ok, []} = Backup.list(store)

    assert {:error, :source_changed} =
             Backup.export(ctx.source.id, store, fn
               1, 2 ->
                 assert {:ok, _} = S3.delete_object(ctx.client, ctx.source.bucket, "docs/two.md")

               _, _ ->
                 :ok
             end)

    assert {:ok, []} = Backup.list(store)
    put(ctx, "two.md", "constant")
    assert {:ok, %{id: manifest, files: 2}} = Backup.export(ctx.source.id, store)
    assert {:ok, [^manifest]} = Backup.list(store)
    assert {:ok, %{written: 2}} = Backup.restore(ctx.destination.id, store, manifest)
    assert {:ok, %{bytes: "after"}} = Files.download(ctx.destination.id, "one.md")
  end

  test "a read-only backup identity can verify and restore without publishing new snapshots",
       ctx do
    alias GSMLG.GaoKnowledge.Backup
    store = backup_store(ctx)
    assert {:ok, %{id: empty, files: 0, bytes: 0}} = Backup.export(ctx.source.id, store)
    assert {:ok, %{written: 0, reused: 0}} = Backup.restore(ctx.destination.id, store, empty)
    put(ctx, "index.md", "source")
    assert {:ok, %{id: id, files: 1}} = Backup.export(ctx.source.id, store)

    recovery = backup_identity(store, ["s3:GetObject"])
    assert {:ok, %{id: ^id, files: 1}} = Backup.verify(recovery, id)
    assert {:ok, %{written: 1}} = Backup.restore(ctx.destination.id, recovery, id)
    assert {:ok, %{bytes: "source"}} = Files.download(ctx.destination.id, "index.md")
    put(ctx, "index.md", "new content")
    assert {:error, {:backup_s3, 403}} = Backup.export(ctx.source.id, recovery)
    assert {:ok, ids} = Backup.list(recovery)
    assert Enum.sort(ids) == Enum.sort([id, empty])
  end

  defp backup_store(ctx) do
    bucket = "backup-" <> Ecto.UUID.generate()
    assert {:ok, _} = BackupProbe.create_bucket(ctx.client, bucket)
    store = %{client: ctx.client, bucket: bucket, prefix: "vault/path"}
    backup_identity(store, ["s3:GetObject", "s3:PutObject"])
  end

  defp backup_identity(store, actions) do
    name = "backup-" <> Ecto.UUID.generate()
    arn = "arn:aws:s3:::" <> store.bucket
    {:ok, %{id: user}} = IAM.User.create_user(name)

    {:ok, %{id: policy}} =
      IAM.Policy.create_policy(name, [
        %{effect: :allow, actions: ["s3:ListBucket"], resources: [arn]},
        %{effect: :allow, actions: actions, resources: [arn <> "/" <> store.prefix <> "/*"]}
      ])

    :ok = IAM.Policy.attach_policy(user, policy)
    {:ok, key} = IAM.AccessKey.create_access_key(user)

    client = %{
      store.client
      | access_key_id: key.access_key_id,
        secret_access_key: key.secret_access_key
    }

    %{store | client: client}
  end

  defp lose_sync_receipt(bundle, request) do
    Repo.query!("""
    CREATE FUNCTION lose_sync_receipt() RETURNS trigger AS $$
    BEGIN
      IF NEW.actor LIKE 'sync:%' AND NEW.result IS NOT NULL THEN
        RAISE EXCEPTION 'lost sync response';
      END IF;
      RETURN NEW;
    END; $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER lose_sync_receipt BEFORE UPDATE ON gao_knowledge_operations
    FOR EACH ROW EXECUTE FUNCTION lose_sync_receipt()
    """)

    try do
      assert_raise Postgrex.Error, ~r/lost sync response/, fn ->
        Sync.request(@actor, bundle, :commit, request)
      end
    after
      Repo.query!("DROP TRIGGER lose_sync_receipt ON gao_knowledge_operations")
      Repo.query!("DROP FUNCTION lose_sync_receipt()")
    end
  end

  defp sync_http(bearer, bundle, action, params) do
    conn =
      Plug.Test.conn(:post, "/api/gao_knowledge/sync/v1/#{bundle}/#{action}", params)
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)
      |> Plug.Conn.put_req_header("accept", "application/json")
      |> Plug.Conn.put_private(:phoenix_endpoint, GSMLG.AdminWeb.Endpoint)
      |> GSMLG.AdminWeb.Router.call([])

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp staged(ctx, actor, scope, id, path, bytes, expected \\ nil) do
    stage = %{
      "scope" => scope,
      "request_id" => id,
      "sha256" => digest(bytes),
      "size" => byte_size(bytes)
    }

    assert {:ok, %{bucket: bucket, key: key}} = Sync.request(actor, ctx.source.id, :stage, stage)
    assert {:ok, _} = S3.put_object(ctx.client, bucket, key, bytes)

    if expected do
      Map.merge(stage, %{"action" => "replace", "path" => path, "expected_revision" => expected})
    else
      Map.merge(stage, %{"action" => "create", "path" => path})
    end
  end

  defp download(bundle, scope, entry) do
    Sync.request(@actor, bundle, :download, %{
      "scope" => scope,
      "path" => entry["path"],
      "revision" => entry["revision"]
    })
  end

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp due_step(bundle) do
    scan = Repo.get!(Scan, bundle)
    assert scan.phase == "idle"

    scan
    |> Ecto.Changeset.change(completed_at: DateTime.add(scan.completed_at, -1, :hour))
    |> Repo.update!()

    Reconciler.step(bundle)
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
