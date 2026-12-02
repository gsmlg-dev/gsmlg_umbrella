ExUnit.start()

defmodule GSMLG.GaoKnowledge.RealMigrationTest do
  use ExUnit.Case, async: false

  alias ExStorageService.IAM
  alias ExStorageServiceSdk, as: S3
  alias GSMLG.GaoKnowledge.{Files, Migration, Operator, Projections, Reconciler}
  alias GSMLG.GaoKnowledge.Migration.{Compatibility, Journal, Plan}
  alias GSMLG.GaoNote.{Attachment, Label, LabelSetting, Note}
  alias GSMLG.Repo
  alias GSMLG.Storage.{Catalog, StorageFile}
  alias GSMLG.Storage.EmbeddedESS.Host

  @source "migration-source-fixture"
  @target "migration-target-fixture"
  @import "migration-import-fixture"
  @import_bundle "import-fixture"
  @bundle "fixture"
  @asset <<0, 127, 255>>

  @tag timeout: 180_000
  test "migrates populated PostgreSQL and signed S3 through the production adapters" do
    root =
      Path.join(
        System.tmp_dir!(),
        "gao-knowledge-migration-" <>
          Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)

    start_database(root)
    client = start_s3(root)

    archived =
      Repo.insert!(%Note{
        title: "Duplicate title",
        content: "archive",
        deleted_at: DateTime.utc_now()
      })

    shared = save_attachment(client, archived.id, "shared", "./policy(v1).txt")

    first =
      Repo.insert!(%Note{
        title: archived.title,
        content:
          "---\r\n# authored\r\ntitle: Existing title\r\n" <>
            "resource: './asset.bin'\r\nsources: {resource: '/files/#{shared.storage_file_id}#line'}\r\n" <>
            "---\r\n[asset](./asset.bin) [diagram](./diagram(v1).svg)"
      })

    second = Repo.insert!(%Note{title: first.title, content: "other"})

    setting =
      Repo.insert!(%LabelSetting{
        name: "Build Number",
        value_type: "number",
        description: "Keep leading zeroes",
        metadata: %{"width" => 4}
      })

    Repo.insert!(%Label{note_id: first.id, label_setting_id: setting.id, value: "0010"})
    save_attachment(client, first.id, "file", "./asset.bin")
    save_attachment(client, first.id, "diagram", "./diagram(v1).svg")

    assert {:ok, %{state: :active}} = Operator.run(["namespace-status", @bundle])
    assert {:error, %{http_status: 409}} = S3.put_object(client, @target, "test", "root")
    assert {:ok, _} = S3.put_object(client, @target, "test/occupied", "unchanged")

    assert {:ok, %{diagnostics: diagnostics}} =
             Migration.plan(@bundle, paths: %{first.id => "occupied/note.md"})

    assert Enum.any?(diagnostics, fn diagnostic ->
             match?(
               %{severity: :error, code: "filesystem_collision", path: "occupied/note.md"},
               diagnostic
             )
           end)

    assert {:ok, %{body: "unchanged"}} = S3.get_object(client, @target, "test/occupied")
    assert {:ok, _} = S3.delete_object(client, @target, "test/occupied")

    shared_key = legacy_key("shared")
    assert {:ok, _} = S3.delete_object(client, @source, shared_key)
    assert {:ok, %{diagnostics: missing}} = Migration.plan(@bundle)

    assert Enum.any?(missing, fn diagnostic ->
             match?(
               %{
                 severity: :error,
                 code: "missing_bytes",
                 kind: "attachment",
                 identity: "shared-database-id"
               },
               diagnostic
             )
           end)

    assert {:ok, _} = S3.put_object(client, @source, shared_key, @asset)
    assert {:ok, %{diagnostics: []}} = Migration.plan(@bundle)
    opts = [protected_storage: true]

    assert {:error, {:migration_plan_invalid, conflicts}} =
             Migration.freeze(@bundle, Keyword.put(opts, :paths, %{second.id => "index.md/foo.md"}))

    assert [
             %{code: "filesystem_collision", path: "index.md/foo.md", reason: "index.md"}
           ] = conflicts

    assert %{mode: "frozen", run_id: nil} = Journal.control()
    assert {:ok, listing} = S3.list_objects_v2(client, @target)
    assert Map.get(listing, "Contents", []) == []

    assert {:ok, run} = Migration.freeze(@bundle, opts)
    assert {:ok, %{copied: 6}} = Migration.copy(run.id, opts)
    assert {:ok, %{copied: 6}} = Migration.copy(run.id, opts)
    assert {:ok, %{state: "cutover"}} = Migration.cutover(run.id, opts)
    assert {:ok, %{state: "cutover"}} = Migration.cutover(run.id, opts)

    assert {:ok, %{path: document_path}} = Migration.lookup(@bundle, :note_api, first.id)

    assert {:ok, %{metadata: %{"api_id" => "file-api-id"}, path: asset_path}} =
             Migration.lookup(@bundle, :attachment_api, {first.id, "file-api-id"})

    assert {:ok, %{body: @asset}} = S3.get_object(client, @target, "test/" <> asset_path)
    assert {:ok, %{body: migrated}} = S3.get_object(client, @target, "test/" <> document_path)
    assert migrated =~ "# authored\r\n"
    assert migrated =~ "\"0010\""
    assert migrated =~ "[asset](./#{first.id}/asset.bin)"
    assert String.ends_with?(migrated, "[diagram](./#{first.id}/diagram%28v1%29.svg)")
    assert migrated =~ "resource: './#{first.id}/asset.bin'\r\n"
    assert migrated =~ "sources: {resource: './#{archived.id}/policy%28v1%29.txt#line'}\r\n"

    assert {:ok, %{content: ^migrated, title: "Existing title"}} =
             Compatibility.note(@bundle, first.id)

    assert {:ok, %{bytes: @asset}} = Compatibility.attachment(@bundle, first.id, "asset.bin")
    assert {:ok, _} = Migration.lookup(@bundle, :note, second.id)
    assert {:error, :not_found} = Migration.lookup(@bundle, :note, archived.id)

    shared_path = "notes/#{archived.id}/policy(v1).txt"

    assert {:ok, %{path: ^shared_path}} =
             Migration.lookup(@bundle, :storage_file, {archived.id, shared.storage_file_id})

    assert {:ok, %{body: @asset}} = S3.get_object(client, @target, "test/" <> shared_path)

    assert {:ok, zip} = Files.export_quiesced(@bundle)

    assert {:ok, %{conflicts: [], rejected: [], written: paths}} =
             Files.import_quiesced(@import_bundle, zip)

    assert Enum.sort(paths) ==
             Enum.sort([
               "index.md",
               document_path,
               asset_path,
               "notes/#{first.id}/diagram(v1).svg",
               "notes/#{second.id}.md",
               shared_path
             ])

    for path <- paths do
      assert {:ok, %{body: source_bytes}} = S3.get_object(client, @target, "test/" <> path)
      assert {:ok, %{body: ^source_bytes}} = S3.get_object(client, @import, path)
    end

    for bundle <- [@bundle, @import_bundle] do
      assert {:ok, :more} = Reconciler.step(bundle, force: true)
      assert {:ok, :idle} = Reconciler.step(bundle)
      assert %{kind: "concept", title: "Existing title"} = Projections.file(bundle, document_path)
      assert %{kind: "index"} = Projections.file(bundle, "index.md")
    end

    assert Projections.links(Projections.file(@bundle, document_path)) ==
             Projections.links(Projections.file(@import_bundle, document_path))

    assert {:ok, 6} = Reconciler.rebuild(@bundle)
    assert Projections.file(@bundle, document_path) == nil

    assert {:ok, %{path: ^asset_path}} =
             Migration.lookup(@bundle, :attachment_api, {first.id, "file-api-id"})

    assert {:ok, :more} = Reconciler.step(@bundle)
    assert {:ok, :idle} = Reconciler.step(@bundle)
    assert %{title: "Existing title"} = Projections.file(@bundle, document_path)
  end

  defp start_database(root) do
    data = Path.join(root, "postgres")
    socket = "'" <> String.replace(root, "'", "'\"'\"'") <> "'"
    port = 5432
    assert {_, 0} = System.cmd("initdb", ["-D", data, "-A", "trust", "-U", "migration_fixture"])

    assert {_, 0} =
             System.cmd("pg_ctl", [
               "-D",
               data,
               "-l",
               Path.join(root, "postgres.log"),
               "-o",
               "-k #{socket} -p #{port} -h ''",
               "start"
             ])

    on_exit(fn -> System.cmd("pg_ctl", ["-D", data, "-m", "immediate", "stop"]) end)
    assert {:ok, _} = Application.ensure_all_started(:ecto_sql)
    assert {:ok, _} = Application.ensure_all_started(:postgrex)

    config = [
      socket_dir: root,
      database: "postgres",
      username: "migration_fixture",
      port: port,
      log: false
    ]

    Application.put_env(:gsmlg, Repo, config)

    assert {:ok, versions, _} =
             Ecto.Migrator.with_repo(Repo, fn repo ->
               path = Path.expand("../../apps/gsmlg/priv/repo/migrations", __DIR__)
               Ecto.Migrator.run(repo, path, :up, all: true, log: false)
             end)

    assert 20_261_201_000_300 in versions
    start_supervised!({Repo, config})
  end

  defp start_s3(root) do
    configure_ess(root)
    assert {:ok, _} = Application.ensure_all_started(:mdex)

    settings = %{
      enabled: true,
      listener_ip: "127.0.0.1",
      listener_port: 0,
      namespace_policy: "dedicated-bucket",
      data_root: root,
      bundles: [
        %{id: @bundle, bucket: @target, prefix: "test/"},
        %{id: @import_bundle, bucket: @import, prefix: ""}
      ]
    }

    host = start_supervised!({Host, settings})

    assert {{Gaoxy.HTTP, :http}, listener, _, _} =
             List.keyfind(Supervisor.which_children(host), {Gaoxy.HTTP, :http}, 0)

    %{local: {:ok, {_, port}}} = Gaoxy.info(listener, :http)
    endpoint = "http://127.0.0.1:#{port}"
    assert {:ok, %{id: user}} = IAM.User.create_user("migration-fixture-user")

    assert {:ok, %{id: policy}} =
             IAM.Policy.create_policy(
               "migration-fixture-policy",
               IAM.Policy.full_access_statements()
             )

    assert :ok = IAM.Policy.attach_policy(user, policy)
    {:ok, access} = IAM.AccessKey.create_access_key(user)

    assert {:ok, client} =
             S3.new(
               endpoint: endpoint,
               region: "us-east-1",
               access_key_id: access.access_key_id,
               secret_access_key: access.secret_access_key
             )

    for bucket <- [@source, @target, @import] do
      assert {:ok, _} = S3.call(client, "CreateBucket", %{"Bucket" => bucket})
    end

    Application.put_all_env(
      gsmlg_storage: [
        s3_endpoint: endpoint,
        s3_access_key_id: access.access_key_id,
        s3_secret_access_key: access.secret_access_key,
        s3_bucket: @source
      ],
      gsmlg_gao_knowledge: [settings: settings]
    )

    client
  end

  defp configure_ess(root) do
    Logger.configure(level: :warning)
    metadata = Path.join(root, "concord")

    Application.put_all_env(
      concord: [
        data_dir: metadata,
        cluster_enabled: true,
        clustering: false,
        vsr: [
          group_id: :migration_fixture,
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
        s3_region: "us-east-1",
        master_key: Base.encode64(:crypto.strong_rand_bytes(32))
      ],
      ex_storage_service_s3: [enabled: false]
    )

    on_exit(fn ->
      Enum.each([:ex_storage_service_s3, :ex_storage_service, :concord], &Application.stop/1)
    end)
  end

  defp legacy_key(identity), do: "legacy/exact % key/" <> identity

  defp save_attachment(client, note_id, identity, path) do
    key = legacy_key(identity)
    assert {:ok, _} = S3.put_object(client, @source, key, @asset)

    assert {:ok, file} =
             Catalog.save(%StorageFile{
               tenant: "gaonote",
               type: "gao_note_attachment",
               filename: Path.basename(path),
               s3_key: key,
               content_type: "application/octet-stream",
               size: byte_size(@asset),
               checksum: Plan.digest(@asset)
             })

    Repo.insert!(%Attachment{
      id: identity <> "-database-id",
      api_id: identity <> "-api-id",
      note_id: note_id,
      storage_file_id: file.id,
      path: path,
      mime: "application/octet-stream"
    })
  end
end
