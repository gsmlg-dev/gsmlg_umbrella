ExUnit.start()

defmodule GSMLG.GaoKnowledge.RealMigrationTest do
  use ExUnit.Case, async: false

  alias ExStorageService.IAM
  alias ExStorageServiceSdk, as: S3
  alias GSMLG.GaoKnowledge.{Migration, Projections, Reconciler}
  alias GSMLG.GaoKnowledge.Migration.{Compatibility, Plan}
  alias GSMLG.GaoNote.{Attachment, Label, LabelSetting, Note}
  alias GSMLG.Repo
  alias GSMLG.Storage.{Catalog, StorageFile}
  alias GSMLG.Storage.EmbeddedESS.Host

  @source "migration-source-fixture"
  @target "migration-target-fixture"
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

    first =
      Repo.insert!(%Note{
        title: "Duplicate title",
        content: "---\r\n# authored\r\ntitle: Existing title\r\n---\r\n[asset](./asset.bin)"
      })

    second = Repo.insert!(%Note{title: first.title, content: "other"})

    archived =
      Repo.insert!(%Note{title: first.title, content: "archive", deleted_at: DateTime.utc_now()})

    setting =
      Repo.insert!(%LabelSetting{
        name: "Build Number",
        value_type: "number",
        description: "Keep leading zeroes",
        metadata: %{"width" => 4}
      })

    Repo.insert!(%Label{note_id: first.id, label_setting_id: setting.id, value: "0010"})
    save_attachment(client, first.id)

    assert {:ok, %{diagnostics: []}} = Migration.plan(@bundle)
    opts = [protected_storage: true]
    assert {:ok, run} = Migration.freeze(@bundle, opts)
    assert {:ok, %{copied: 4}} = Migration.copy(run.id, opts)
    assert {:ok, %{copied: 4}} = Migration.copy(run.id, opts)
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

    assert {:ok, %{content: ^migrated, title: "Existing title"}} =
             Compatibility.note(@bundle, first.id)

    assert {:ok, %{bytes: @asset}} = Compatibility.attachment(@bundle, first.id, "asset.bin")
    assert {:ok, _} = Migration.lookup(@bundle, :note, second.id)
    assert {:error, :not_found} = Migration.lookup(@bundle, :note, archived.id)

    assert {:ok, :more} = Reconciler.step(@bundle, force: true)
    assert {:ok, :idle} = Reconciler.step(@bundle)
    assert %{title: "Existing title"} = Projections.file(@bundle, document_path)

    assert {:ok, 4} = Reconciler.rebuild(@bundle)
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
    assert {_, 0} = System.cmd("initdb", ["-D", data, "-A", "trust", "-U", "migration_fixture"])

    assert {_, 0} =
             System.cmd("pg_ctl", [
               "-D",
               data,
               "-l",
               Path.join(root, "postgres.log"),
               "-o",
               "-k #{socket} -h ''",
               "start"
             ])

    on_exit(fn -> System.cmd("pg_ctl", ["-D", data, "-m", "immediate", "stop"]) end)
    assert {:ok, _} = Application.ensure_all_started(:ecto_sql)
    assert {:ok, _} = Application.ensure_all_started(:postgrex)

    config = [
      socket_dir: root,
      database: "postgres",
      username: "migration_fixture",
      port: 5432,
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
    host = start_supervised!({Host, %{listener_ip: "127.0.0.1", listener_port: 0}})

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

    assert {:ok, _} = S3.call(client, "CreateBucket", %{"Bucket" => @source})
    assert {:ok, _} = S3.call(client, "CreateBucket", %{"Bucket" => @target})

    Application.put_all_env(
      gsmlg_storage: [
        s3_endpoint: endpoint,
        s3_access_key_id: access.access_key_id,
        s3_secret_access_key: access.secret_access_key,
        s3_bucket: @source
      ],
      gsmlg_gao_knowledge: [
        settings: %{
          enabled: true,
          data_root: root,
          bundles: [%{id: @bundle, bucket: @target, prefix: "test/"}]
        }
      ]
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

  defp save_attachment(client, note_id) do
    key = "legacy/exact % key"
    assert {:ok, _} = S3.put_object(client, @source, key, @asset)

    assert {:ok, file} =
             Catalog.save(%StorageFile{
               tenant: "gaonote",
               type: "gao_note_attachment",
               filename: "asset.bin",
               s3_key: key,
               content_type: "application/octet-stream",
               size: byte_size(@asset),
               checksum: Plan.digest(@asset)
             })

    Repo.insert!(%Attachment{
      id: "file-database-id",
      api_id: "file-api-id",
      note_id: note_id,
      storage_file_id: file.id,
      path: "./asset.bin",
      mime: "application/octet-stream"
    })
  end
end
