ExUnit.start()

defmodule GSMLG.GaoKnowledge.RetirementUpgradeTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias GSMLG.GaoKnowledge.State
  alias GSMLG.Repo
  alias GSMLG.Storage.StorageFile

  @previous_version 20_261_201_000_400
  @retirement_version 20_261_203_000_000
  @purge_version 20_261_203_000_100
  @sync_version 20_261_212_000_000
  @signature_version 20_261_226_000_000
  @retired_tables ~w(
    gao_notes gao_note_attachments gao_note_labels gao_note_label_settings
    gao_note_category_settings gao_note_logs gao_note_mcp_settings
    gao_note_sync_peers gao_note_sync_records gao_note_sync_pins
    gao_knowledge_migration_runs gao_knowledge_migration_items gao_knowledge_legacy_state
  )

  setup do
    previous = System.get_env("GSMLG_RETIRE_GAO_NOTE_DATA")
    System.delete_env("GSMLG_RETIRE_GAO_NOTE_DATA")

    on_exit(fn ->
      if previous,
        do: System.put_env("GSMLG_RETIRE_GAO_NOTE_DATA", previous),
        else: System.delete_env("GSMLG_RETIRE_GAO_NOTE_DATA")
    end)

    root =
      Path.join(
        System.tmp_dir!(),
        "gao-knowledge-retirement-" <>
          Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    start_database(root)

    :ok
  end

  @tag timeout: 180_000
  test "populated upgrade preserves sources and later manual purge requires confirmation" do
    user = "retirement-preserved-user"

    Repo.query!(
      "INSERT INTO users (id, username, inserted_at, updated_at) VALUES ($1, $1, now(), now())",
      [user]
    )

    retired_storage = seed_storage()
    seed_legacy(user, hd(retired_storage))
    knowledge = seed_knowledge()
    retained_jobs = seed_jobs()

    for table <- @retired_tables do
      assert %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM #{table}")
      assert count > 0
    end

    # The upgrade must also work when a previously frozen migration is abandoned.
    Repo.query!("UPDATE gao_knowledge_legacy_state SET mode = 'frozen'")

    log =
      capture_log(fn ->
        assert [@retirement_version] = migrate(:up, to: @retirement_version)
      end)

    assert log =~ "Populated GaoNote sources were preserved"
    assert log =~ "20261203000100"
    assert log =~ "GSMLG_RETIRE_GAO_NOTE_DATA=1"
    complete_upgrade()
    scan = Repo.get!(State.Scan, "retirement-knowledge")
    assert is_nil(scan.sync_epoch)
    assert is_nil(scan.scan_signature)
    epoch = Ecto.UUID.generate()
    Repo.update!(Ecto.Changeset.change(scan, sync_epoch: epoch))

    change =
      Repo.insert!(%State.Change{
        bundle: scan.bundle,
        path: "docs/current.md",
        operation_id: knowledge.operation,
        head_revision: 1
      })

    assert Enum.all?(Ecto.Migrator.migrations(Repo, migrations()), fn {state, _version, _name} ->
             state == :up
           end)

    for table <- @retired_tables do
      assert %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM #{table}")
      assert count > 0
    end

    assert Enum.all?(retired_storage, &Repo.get(StorageFile, &1))
    assert %{rows: [[7]]} = Repo.query!("SELECT count(*) FROM styx_jobs")

    assert %{rows: [[1]]} =
             Repo.query!("SELECT count(*) FROM schema_migrations WHERE version = $1", [
               @retirement_version
             ])

    assert_manual_purge_refused()
    assert Enum.all?(retired_storage, &Repo.get(StorageFile, &1))
    assert %{rows: [[7]]} = Repo.query!("SELECT count(*) FROM styx_jobs")

    System.put_env("GSMLG_RETIRE_GAO_NOTE_DATA", "1")
    assert [@purge_version] = manual_migrate(:up)
    System.delete_env("GSMLG_RETIRE_GAO_NOTE_DATA")

    for table <- @retired_tables do
      assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass($1)::text", [table])
    end

    assert %{rows: [[nil]]} =
             Repo.query!("SELECT to_regprocedure('gao_knowledge_fence_legacy_write()')::text")

    assert %{rows: [[^user]]} = Repo.query!("SELECT id FROM users")
    assert Enum.sort(retained_jobs) == Repo.all(from_job_ids())
    assert Enum.all?(retired_storage, &is_nil(Repo.get(StorageFile, &1)))

    assert %{rows: rows} =
             Repo.query!("SELECT tenant, type FROM storage_files ORDER BY tenant, type")

    assert rows == [
             ["gaonote", "avatar"],
             ["shared", "attachment"],
             ["shared", "gao_note_attachment_backup"]
           ]

    assert %{rows: ^rows} =
             Repo.query!("SELECT tenant, type FROM storage_folders ORDER BY tenant, type")

    assert %{path: "docs/current.md", body: "Current file"} =
             Repo.get!(State.File, knowledge.file)

    assert Repo.get!(State.Operation, knowledge.operation).result == %{"preserved" => true}
    assert %{phase: "idle", sync_epoch: ^epoch} = Repo.get!(State.Scan, "retirement-knowledge")
    assert Repo.get!(State.Change, change.id) == change
    assert Repo.get!(State.Index, knowledge.file).status == "ready"

    assert %{rows: [[1]]} =
             Repo.query!("SELECT count(*) FROM gao_knowledge_links WHERE file_id = $1", [
               knowledge.file
             ])

    assert %{rows: [[1]]} = Repo.query!("SELECT count(*) FROM storage_config")

    assert [] = migrate(:up, to: @retirement_version)
    assert [] = manual_migrate(:up)

    assert_raise Ecto.MigrationError, ~r/GaoNote retirement is irreversible/, fn ->
      manual_migrate(:down)
    end

    assert Repo.get!(State.File, knowledge.file).body == "Current file"

    assert %{rows: [[1]]} =
             Repo.query!("SELECT count(*) FROM schema_migrations WHERE version = $1", [
               @retirement_version
             ])
  end

  @tag timeout: 180_000
  test "fresh empty installation retires empty tables without the data-loss flag" do
    assert System.get_env("GSMLG_RETIRE_GAO_NOTE_DATA") == nil
    assert [@retirement_version] = migrate(:up, to: @retirement_version)
    complete_upgrade()
    assert %{rows: [[nil]]} = Repo.query!("SELECT to_regclass('gao_notes')::text")
    assert %{rows: [["storage_files"]]} = Repo.query!("SELECT to_regclass('storage_files')::text")
  end

  for source <- [:file, :folder, :job] do
    @tag timeout: 180_000
    test "populated shared #{source} rows survive normal upgrade until manual purge" do
      source = unquote(source)
      table = seed_shared_source(source)

      log =
        capture_log(fn ->
          assert [@retirement_version] = migrate(:up, to: @retirement_version)
        end)

      assert log =~ "Populated GaoNote sources were preserved"
      complete_upgrade()
      assert %{rows: [[1]]} = Repo.query!("SELECT count(*) FROM #{table}")
      assert %{rows: [["gao_notes"]]} = Repo.query!("SELECT to_regclass('gao_notes')::text")
      assert_manual_purge_refused()
      assert %{rows: [[1]]} = Repo.query!("SELECT count(*) FROM #{table}")

      System.put_env("GSMLG_RETIRE_GAO_NOTE_DATA", "1")
      assert [@purge_version] = manual_migrate(:up)
      System.delete_env("GSMLG_RETIRE_GAO_NOTE_DATA")
      assert %{rows: [[0]]} = Repo.query!("SELECT count(*) FROM #{table}")
    end
  end

  defp complete_upgrade do
    assert [@sync_version, @signature_version] = migrate(:up, all: true)
    assert [] = migrate(:up, all: true)
    assert 0 == Repo.aggregate(State.Change, :count)
  end

  defp seed_shared_source(:file) do
    Repo.insert!(%StorageFile{
      tenant: "custom",
      type: "gao_note_attachment",
      filename: "fixture.bin",
      s3_key: "retired/fixture.bin",
      content_type: "application/octet-stream",
      size: 1
    })

    "storage_files"
  end

  defp seed_shared_source(:folder) do
    Repo.query!(
      "INSERT INTO storage_folders (id, tenant, type, inserted_at, updated_at) VALUES ($1, 'gao_note', 'asset', now(), now())",
      [Ecto.UUID.dump!(Ecto.UUID.generate())]
    )

    "storage_folders"
  end

  defp seed_shared_source(:job) do
    Repo.query!("INSERT INTO styx_jobs (worker) VALUES ('GSMLG.GaoNote.Workers.IndexWorker')")
    "styx_jobs"
  end

  defp assert_manual_purge_refused do
    assert_raise Ecto.MigrationError, ~r/GSMLG_RETIRE_GAO_NOTE_DATA=1/, fn ->
      manual_migrate(:up)
    end
  end

  defp manual_migrate(direction) do
    path = Path.expand("../../apps/gsmlg/priv/repo/manual_migrations", __DIR__)
    Ecto.Migrator.run(Repo, path, direction, to: @purge_version, log: false)
  end

  defp start_database(root) do
    data = Path.join(root, "postgres")
    socket = "'" <> String.replace(root, "'", "'\"'\"'") <> "'"
    assert {_, 0} = System.cmd("initdb", ["-D", data, "-A", "trust", "-U", "retirement_fixture"])

    assert {_, 0} =
             System.cmd("pg_ctl", [
               "-D",
               data,
               "-l",
               Path.join(root, "postgres.log"),
               "-o",
               "-k #{socket} -p 5432 -h ''",
               "start"
             ])

    on_exit(fn -> System.cmd("pg_ctl", ["-D", data, "-m", "immediate", "stop"]) end)
    assert {:ok, _} = Application.ensure_all_started(:ecto_sql)
    assert {:ok, _} = Application.ensure_all_started(:postgrex)

    config = [
      socket_dir: root,
      database: "postgres",
      username: "retirement_fixture",
      port: 5432,
      log: false
    ]

    Application.put_env(:gsmlg, Repo, config)

    assert {:ok, versions, _} =
             Ecto.Migrator.with_repo(Repo, fn repo ->
               Ecto.Migrator.run(repo, migrations(), :up, to: @previous_version, log: false)
             end)

    assert @previous_version in versions
    start_supervised!({Repo, config})
  end

  defp migrate(direction, options) do
    Ecto.Migrator.run(Repo, migrations(), direction, Keyword.put(options, :log, false))
  end

  defp migrations, do: Path.expand("../../apps/gsmlg/priv/repo/migrations", __DIR__)

  defp seed_storage do
    Repo.query!(
      "INSERT INTO storage_config (id, s3_bucket, inserted_at, updated_at) VALUES (1, 'preserved-shared-bucket', now(), now())"
    )

    retired = [
      {"custom", "gao_note_attachment"},
      {"custom", "gao_note_asset"},
      {"gao_note", "asset"},
      {"gao_note", "attachment"}
    ]

    preserved = [
      {"shared", "attachment"},
      {"gaonote", "avatar"},
      {"shared", "gao_note_attachment_backup"}
    ]

    ids =
      for {tenant, type} <- retired ++ preserved do
        file =
          Repo.insert!(%StorageFile{
            tenant: tenant,
            type: type,
            filename: "fixture.bin",
            s3_key: "#{tenant}/#{type}/fixture.bin",
            content_type: "application/octet-stream",
            size: 1
          })

        Repo.query!(
          "INSERT INTO storage_folders (id, tenant, type, inserted_at, updated_at) VALUES ($1::uuid, $2, $3, now(), now())",
          [Ecto.UUID.dump!(Ecto.UUID.generate()), tenant, type]
        )

        file.id
      end

    Enum.take(ids, length(retired))
  end

  defp seed_legacy(user, storage_id) do
    note = Ecto.UUID.generate()
    label = Ecto.UUID.generate()
    peer = Ecto.UUID.generate()
    run = Ecto.UUID.generate()
    uuid = fn id -> Ecto.UUID.dump!(id) end

    Repo.query!(
      "INSERT INTO gao_notes (id, title, content, revision, created_at, updated_at) VALUES ($1, 'Retired', 'Retired content', 1, now(), now())",
      [uuid.(note)]
    )

    Repo.query!(
      "INSERT INTO gao_note_label_settings (id, name, inserted_at, updated_at) VALUES ($1, 'Retired label', now(), now())",
      [uuid.(label)]
    )

    Repo.query!(
      "INSERT INTO gao_note_labels (note_id, label_setting_id, value, inserted_at, updated_at) VALUES ($1, $2, 'Retired value', now(), now())",
      [uuid.(note), uuid.(label)]
    )

    Repo.query!(
      "INSERT INTO gao_note_category_settings (id, label_setting_id, position, inserted_at, updated_at) VALUES ($1, $2, 0, now(), now())",
      [uuid.(Ecto.UUID.generate()), uuid.(label)]
    )

    Repo.query!(
      "INSERT INTO gao_note_attachments (id, api_id, note_id, storage_file_id, path, mime, description, inserted_at, updated_at) VALUES ('retired-file', 'retired-api', $1, $2, './retired.bin', 'application/octet-stream', '', now(), now())",
      [uuid.(note), uuid.(storage_id)]
    )

    Repo.query!(
      "INSERT INTO gao_note_logs (id, action, entity_type, entity_id, note_id, created_at) VALUES ($1, 'retired', 'note', $2, $3, now())",
      [uuid.(Ecto.UUID.generate()), note, uuid.(note)]
    )

    Repo.query!(
      "INSERT INTO gao_note_mcp_settings (id, api_key_hash, api_key_hint, actor_id, inserted_at, updated_at) VALUES ('retired', 'retired-hash', 'retired', $1, now(), now())",
      [user]
    )

    Repo.query!(
      "INSERT INTO gao_note_sync_peers (id, certificate_fingerprint, actor_id, allowed_selectors, inserted_at, updated_at) VALUES ($1, 'retired-fingerprint', $2, ARRAY['retired'], now(), now())",
      [uuid.(peer), user]
    )

    Repo.query!(
      "INSERT INTO gao_note_sync_records (id, kind, peer_id, note_id, data, inserted_at, updated_at) VALUES ('retired-record', 'member', $1, $2, '{\"retired\":true}', now(), now())",
      [uuid.(peer), uuid.(note)]
    )

    Repo.query!(
      "INSERT INTO gao_note_sync_pins (owner_id, storage_file_id) VALUES ('retired-record', $1)",
      [uuid.(storage_id)]
    )

    Repo.query!(
      "INSERT INTO gao_knowledge_migration_runs (id, bundle_id, source_checkpoint, target_identity, path_map, summary, state, inserted_at, updated_at) VALUES ($1, 'retired-bundle', 'retired-checkpoint', '{}', '{}', '{}', 'frozen', now(), now())",
      [uuid.(run)]
    )

    Repo.query!(
      "INSERT INTO gao_knowledge_migration_items (run_id, kind, identity, original, metadata, state, inserted_at, updated_at) VALUES ($1, 'note', $2, $3, '{}', 'retained', now(), now())",
      [uuid.(run), note, "Retired original bytes"]
    )

    Repo.query!(
      "UPDATE gao_knowledge_legacy_state SET run_id = $1, bundle_id = 'retired-bundle'",
      [uuid.(run)]
    )
  end

  defp seed_knowledge do
    file =
      Repo.insert!(%State.File{
        bundle: "retirement-knowledge",
        backend_id: "fixture",
        bucket_generation: "fixture",
        object_key: "docs/current.md",
        path: "docs/current.md",
        revision: "fixture",
        digest: "fixture",
        size: 12,
        kind: "concept",
        body: "Current file"
      })

    operation =
      Repo.insert!(%State.Operation{
        id: Ecto.UUID.generate(),
        bundle: file.bundle,
        actor: "preserved",
        request_id: "preserved",
        object_key: file.object_key,
        fingerprint: <<1>>,
        result: %{"preserved" => true}
      })

    Repo.insert!(%State.Scan{bundle: file.bundle, phase: "idle"})

    Repo.insert!(%State.Index{
      file_id: file.id,
      external_id: Ecto.UUID.generate(),
      desired_revision: file.revision,
      indexed_revision: file.revision,
      status: "ready",
      profile: "fixture",
      requested_at: DateTime.utc_now(),
      next_attempt_at: DateTime.utc_now()
    })

    Repo.insert!(%State.Link{
      file_id: file.id,
      position: 0,
      revision: file.revision,
      target_path: "docs",
      reference: %{"kind" => "directory"}
    })

    %{file: file.id, operation: operation.id}
  end

  defp seed_jobs do
    retired = [
      "GSMLG.GaoNote.Workers.IndexWorker",
      "GSMLG.GaoNote.Workers.StorageFilePurgeWorker",
      "Elixir.GSMLG.GaoNote.Workers.IndexWorker",
      "Elixir.GSMLG.GaoNote.Workers.StorageFilePurgeWorker"
    ]

    preserved = [
      "GSMLG.Blog.Workers.TranslationWorker",
      "GSMLG.Storage.CleanupWorker",
      "GSMLG.GaoNote.Workers.IndexWorkerBackup"
    ]

    ids =
      for worker <- retired ++ preserved do
        %{rows: [[id]]} =
          Repo.query!(
            "INSERT INTO styx_jobs (worker, args) VALUES ($1, '{\"fixture\":true}') RETURNING id",
            [worker]
          )

        id
      end

    Enum.drop(ids, length(retired))
  end

  defp from_job_ids do
    import Ecto.Query
    from(job in "styx_jobs", order_by: job.id, select: job.id)
  end
end
