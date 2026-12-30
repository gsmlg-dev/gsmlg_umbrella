# MIX_ENV=test SKIP_SANDBOX_POOL=true mix run --no-start scripts/test/gao_disaster_recovery.exs
Code.require_file("support/gao_backup_probe.exs", __DIR__)

defmodule GSMLG.GaoKnowledge.DisasterRecovery do
  @moduledoc false
  alias ExStorageService.IAM
  alias ExStorageService.Metadata.FilesystemNamespace
  alias GSMLG.GaoKnowledge
  alias GSMLG.GaoKnowledge.{BackupProbe, Bundle, Files, Operator, Projections}
  alias GSMLG.GaoKnowledge.State.{Operation, Scan}
  alias GSMLG.Repo
  alias GSMLG.Storage.S3Client
  alias GSMLG.Storage.EmbeddedESS.Host

  @port 56183
  @database "gao_knowledge_drill"
  @pg_env ~w(PGHOST PGHOSTADDR PGPORT PGSERVICE PGSERVICEFILE PGUSER PGDATABASE PGDATA
             PGPASSWORD PGPASSFILE PGOPTIONS PGSSLMODE PGTARGETSESSIONATTRS DATABASE_URL)
  @source %{id: "source", bucket: "gao-drill-source", prefix: "docs/"}
  @target %{id: "restore", bucket: "gao-drill-restore", prefix: ""}
  @vault "gao-drill-backup"
  @actor %{id: "drill-editor"}

  def run([]) do
    root = Path.join(System.tmp_dir!(), "gao-drill-#{Ecto.UUID.generate()}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)

    try do
      # A separate ESS server stays up while both service roots are offline.
      {server, port} = start_ess(Path.join(root, "vault"), secret())
      {:ok, _} = BackupProbe.create_bucket(client(port, admin()), @vault)
      writer = backup_key("publisher", ["s3:GetObject", "s3:PutObject"])
      reader = backup_key("recovery", ["s3:GetObject"])
      save(root, "keys", %{master: secret(), signing: secret()})
      save(root, "backup", %{port: port, key: writer})

      cluster(root, "initial", fn db ->
        phase(root, db, "seed")
        # The service VM has exited. Both stores are now quiescent.
        timed("cold_backup", fn ->
          postgres("pg_dump", db, ["-Fc", "-f", Path.join(root, "db.dump")])
          File.cp_r!(Path.join(root, "service"), Path.join(root, "snapshot"))
        end)
      end)

      File.rm_rf!(Path.join(root, "service"))
      save(root, "backup", %{port: port, key: reader})
      cluster(root, "empty", &phase(root, &1, "content"))
      stop_ess(server)

      timed("coordinated_recovery", fn ->
        cluster(root, "recovered", fn db ->
          File.cp_r!(Path.join(root, "snapshot"), Path.join(root, "service"))
          postgres("pg_restore", db, ["--exit-on-error", Path.join(root, "db.dump")])
          phase(root, db, "recover")
        end)
      end)

      IO.puts("Gao Knowledge disaster recovery passed")
    after
      File.rm_rf!(root)
    end
  end

  def run([name, root, db]) when name in ["seed", "content", "recover"] do
    %{"master" => master, "signing" => signing} = load(root, "keys")
    Application.put_env(:gsmlg_admin_web, GSMLG.AdminWeb.Endpoint, secret_key_base: signing)
    start_repo(db, name)
    directory = Path.join(root, if(name == "content", do: "empty-service", else: "service"))
    {host, port} = start_ess(directory, master)
    bundle = if name == "content", do: @target, else: @source
    configure(root, directory, bundle)

    case name do
      "seed" -> seed(root, port)
      "content" -> content(root, port)
      "recover" -> recover(root, port)
    end

    stop_ess(host)
    Repo.stop()
  end

  defp cluster(root, name, fun) do
    db = Path.join(root, name)
    File.write!(db <> ".pw", secret())

    command("initdb", [
      "-D",
      db,
      "--no-instructions",
      "--no-locale",
      "-E",
      "UTF8",
      "-U",
      "drill",
      "-A",
      "scram-sha-256",
      "--pwfile",
      db <> ".pw"
    ])

    opts = "-p #{@port} -h 127.0.0.1 -k '' -c shared_buffers=16MB -c max_connections=20"
    command("pg_ctl", ["-D", db, "-l", db <> ".log", "-o", opts, "-w", "start"])

    try do
      postgres("createdb", db, ["--maintenance-db=postgres", @database])
      fun.(db)
    after
      command("pg_ctl", ["-D", db, "-m", "fast", "-w", "stop"])
      File.rm_rf!(db)
    end
  end

  defp postgres(program, db, args) do
    connection = ["-h", "127.0.0.1", "-p", Integer.to_string(@port), "-U", "drill"]
    database = if program == "createdb", do: [], else: ["-d", @database]
    command(program, connection ++ database ++ args, [{"PGPASSWORD", File.read!(db <> ".pw")}])
  end

  defp phase(root, db, name) do
    # The parent already compiled the test build. Each service gets a fresh VM.
    timed(name, fn ->
      command("mix", ["run", "--no-compile", "--no-start", __ENV__.file, name, root, db], [
        {"MIX_ENV", "test"},
        {"SKIP_SANDBOX_POOL", "true"}
      ])
    end)
  end

  defp command(program, args, env \\ []) do
    isolated = Map.merge(Map.new(@pg_env, &{&1, nil}), Map.new(env))
    {_, status} = System.cmd(program, args, into: IO.stream(), env: isolated)
    if status != 0, do: raise("#{program} failed with status #{status}")
  end

  defp start_repo(db, name) do
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    Application.put_env(:gsmlg, Repo,
      hostname: "127.0.0.1",
      password: File.read!(db <> ".pw"),
      port: @port,
      username: "drill",
      database: @database,
      pool_size: 4,
      log: false
    )

    {:ok, _} = Repo.start_link()

    %{rows: [[@database, "drill", "127.0.0.1", @port]]} =
      Repo.query!(
        "SELECT current_database(), current_user, host(inet_server_addr()), inet_server_port()"
      )

    if name != "recover" do
      path = Path.expand("../../apps/gsmlg/priv/repo/migrations", __DIR__)
      [_ | _] = Ecto.Migrator.run(Repo, path, :up, all: true, log: false)
    end
  end

  defp start_ess(root, master) do
    metadata = Path.join(root, "metadata")

    Application.put_all_env(
      concord: [
        data_dir: metadata,
        cluster_enabled: true,
        clustering: false,
        vsr: [
          group_id: :gao_drill,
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
        master_key: master
      ],
      ex_storage_service_s3: [enabled: false]
    )

    {:ok, _} = Application.ensure_all_started(:ex_storage_service_sdk)
    {:ok, host} = Host.start_link(%{listener_ip: "127.0.0.1", listener_port: 0})
    {_, listener, _, _} = List.keyfind(Supervisor.which_children(host), {Gaoxy.HTTP, :http}, 0)
    %{local: {:ok, {{127, 0, 0, 1}, port}}} = Gaoxy.info(listener, :http)
    {host, port}
  end

  defp stop_ess(host) do
    :ok = Supervisor.stop(host)

    for app <- [:ex_storage_service_s3, :ex_storage_service, :concord] do
      :ok = Application.stop(app)
    end
  end

  defp configure(root, directory, bundle) do
    %{"port" => port, "key" => key} = load(root, "backup")
    System.delete_env("GAO_KNOWLEDGE_BACKUP_SESSION_TOKEN")
    System.put_env("GAO_KNOWLEDGE_BACKUP_ACCESS_KEY_ID", key["id"])
    System.put_env("GAO_KNOWLEDGE_BACKUP_SECRET_ACCESS_KEY", key["secret"])

    Application.put_env(:gsmlg_gao_knowledge, :settings, %{
      enabled: true,
      data_root: directory,
      bundles: [bundle],
      scan_page_size: 2,
      scan_interval_ms: 60_000,
      semantic_index: false,
      backup_bucket: @vault,
      backup_prefix: "drill",
      backup_region: "us-east-1",
      backup_endpoint: "http://127.0.0.1:#{port}"
    })
  end

  defp admin, do: access_key("admin", IAM.Policy.full_access_statements())

  defp backup_key(name, actions) do
    arn = "arn:aws:s3:::" <> @vault

    access_key(name, [
      %{effect: :allow, actions: ["s3:ListBucket"], resources: [arn]},
      %{effect: :allow, actions: actions, resources: [arn <> "/drill/*"]}
    ])
  end

  defp access_key(name, permissions) do
    {:ok, %{id: user}} = IAM.User.create_user(name)
    {:ok, %{id: policy}} = IAM.Policy.create_policy(name, permissions)
    :ok = IAM.Policy.attach_policy(user, policy)
    {:ok, key} = IAM.AccessKey.create_access_key(user)
    %{"id" => key.access_key_id, "secret" => key.secret_access_key}
  end

  defp client(port, key) do
    {:ok, s3} =
      S3Client.new(
        endpoint: "http://127.0.0.1:#{port}",
        region: "us-east-1",
        access_key_id: key["id"],
        secret_access_key: key["secret"]
      )

    s3
  end

  defp seed(root, port) do
    key = admin()
    s3 = client(port, key)
    :ok = FilesystemNamespace.enable(@source.bucket, directories: ["docs"])
    {:ok, _} = BackupProbe.create_bucket(s3, @source.bucket)

    for {path, body} <- [
          {"docs/index.md", "# Catalog\n[attachment](index/file.bin)"},
          {"docs/note.md", "# Initial"},
          {"docs/.private", "private"},
          {"other", "outside"}
        ] do
      {:ok, _} =
        BackupProbe.seed_object(s3, @source.bucket, path, body, %{
          "ContentType" => "text/markdown",
          "Metadata" => %{"owner" => "drill"},
          "Tagging" => "kind=manual"
        })
    end

    # Exercise the 8 MiB block boundary without holding the upload in memory.
    path = Path.join(root, "upload.bin")
    chunk = :binary.copy(<<0, 1, 255, 254>>, 16_384)

    File.open!(path, [:write, :binary], fn file ->
      for _ <- 1..129, do: :ok = IO.binwrite(file, chunk)
    end)

    {:ok, _} = Files.upload_file(@source.id, "index/file.bin", path, "application/octet-stream")
    File.rm!(path)

    args = %{"bundle" => @source.id, "path" => "note.md"}
    {:ok, %{revision: revision}} = GaoKnowledge.read(@actor, args)

    edit =
      Map.merge(args, %{
        "expected_revision" => revision,
        "request_id" => "drill-edit",
        "edits" => [%{"old_text" => "Initial", "new_text" => "Restored"}]
      })

    {:ok, %{"committed" => true, "operation_id" => id, "revision" => committed}} =
      GaoKnowledge.edit(@actor, edit)

    scan(@source.id)

    {:ok, %{files: 3} = report} = timed("export", fn -> Operator.run(["backup", @source.id]) end)
    all = inventory(s3, @source.bucket)
    5 = map_size(all)

    visible =
      for {"docs/" <> path, entry} <- all, path != ".private", into: %{}, do: {path, entry}

    true = report.bytes == Enum.sum_by(visible, fn {_, [size, _]} -> size end)
    IO.puts("snapshot=#{report.id} files=#{report.files} bytes=#{report.bytes}")

    save(root, "expected", %{
      report: report,
      visible: visible,
      all: all,
      edit: edit,
      id: id,
      revision: committed,
      node: node(),
      scan: scan_identity(),
      receipt: Repo.get!(Operation, id).result
    })

    save(root, "iam", key)
  end

  defp content(root, port) do
    %{"report" => %{"id" => id} = report, "visible" => expected} = load(root, "expected")
    s3 = client(port, admin())
    :ok = FilesystemNamespace.enable(@target.bucket)
    {:ok, _} = BackupProbe.create_bucket(s3, @target.bucket)
    {:ok, [^id]} = Operator.run(["backup-list"])
    {:ok, verified} = timed("verify", fn -> Operator.run(["backup-verify", id]) end)
    ^report = Map.new(verified, fn {key, value} -> {to_string(key), value} end)
    restore = fn -> Operator.run(["backup-restore", @target.id, id]) end
    {:ok, %{written: 3, reused: 0}} = timed("restore", restore)
    {:ok, %{written: 0, reused: 3}} = timed("retry", restore)
    :ok = Files.delete(@target.id, "note.md")
    {:ok, _} = Files.upload(@target.id, "extra", "retained", "text/plain")
    {:error, :destination_conflict} = restore.()
    {:error, :not_found} = Files.download(@target.id, "note.md")
    {:ok, %{bytes: "retained"}} = Files.download(@target.id, "extra")
    :ok = Files.delete(@target.id, "extra")
    {:ok, %{written: 1, reused: 2}} = timed("resume", restore)
    ^expected = inventory(s3, @target.bucket)

    {:ok,
     %{
       content_type: "text/markdown",
       metadata: %{"owner" => "drill"},
       attributes: %{tags: %{"kind" => "manual"}}
     }} = Files.download(@target.id, "index.md")

    scan(@target.id)
    IO.puts("content sha256=3 written/reused=3/0,0/3,1/2 conflict=preserved search=ok")
  end

  defp recover(root, port) do
    %{
      "all" => all,
      "node" => identity,
      "scan" => scan,
      "receipt" => receipt,
      "edit" => edit,
      "id" => id,
      "revision" => committed
    } = load(root, "expected")

    ^identity = to_string(node())
    ^scan = scan_identity()
    ^receipt = Repo.get!(Operation, id).result

    {:ok, %{state: :active, directories: ["docs"]}} =
      Operator.run(["namespace-status", @source.id])

    s3 = client(port, load(root, "iam"))
    ^all = inventory(s3, @source.bucket)

    {:error, %{http_status: 403}} =
      ExStorageServiceSdk.head_object(
        %{s3 | access_key_id: "unknown-drill-identity"},
        @source.bucket,
        "docs/index.md"
      )

    search(@source.id)

    {:ok,
     %{
       "operation_id" => ^id,
       "committed" => true,
       "fresh_read_required" => false,
       "revision" => ^committed
     }} =
      GaoKnowledge.edit(@actor, edit)

    {:error, :idempotency_conflict} =
      GaoKnowledge.edit(@actor, put_in(edit, ["path"], "index.md"))

    ^receipt = Repo.get!(Operation, id).result
    ^all = inventory(s3, @source.bucket)
    scan(@source.id)

    IO.puts(
      "service sha256=5 iam=ok namespace=active scan=ok receipt=replayed conflict=preserved"
    )
  end

  defp inventory(client, bucket) do
    backend = %{client: client, bucket: bucket}
    {:ok, objects} = S3Client.list_objects(backend)

    Map.new(objects, fn %{key: key, size: size} ->
      start = fn 200, ^size, nil -> :crypto.hash_init(:sha256) end
      write = fn sha, bytes -> {:ok, :crypto.hash_update(sha, bytes)} end
      {:ok, state} = S3Client.stream_object(backend, key, size, :full, start, write, resume: true)
      {key, [size, Base.encode16(:crypto.hash_final(state), case: :lower)]}
    end)
  end

  defp scan_identity do
    %{identity: identity, scan_signature: signature, sync_epoch: epoch} =
      Repo.get!(Scan, @source.id)

    true = Enum.all?([identity, signature, epoch], &is_binary/1)
    Bundle.identity({identity, signature, epoch})
  end

  defp scan(bundle, left \\ 20)
  defp scan(_, 0), do: raise("scan did not converge")

  defp scan(bundle, left) do
    case Operator.run(["scan", bundle]) do
      {:ok, :more} ->
        scan(bundle, left - 1)

      {:ok, :idle} ->
        {:ok, %{phase: "idle", error: nil, backlog: 0}} = Operator.run(["status", bundle])
        search(bundle)
    end
  end

  defp search(bundle) do
    {:ok, [%{path: "note.md"}]} = Projections.search(bundle, "Restored")
  end

  defp secret, do: Base.encode64(:crypto.strong_rand_bytes(32))
  defp save(root, name, data), do: File.write!(Path.join(root, name), Jason.encode!(data))
  defp load(root, name), do: root |> Path.join(name) |> File.read!() |> Jason.decode!()

  defp timed(name, fun) do
    {us, result} = :timer.tc(fun)
    IO.puts("stage=#{name} elapsed_ms=#{div(us, 1_000)}")
    result
  end
end

:test = Mix.env()
Logger.configure(level: :warning)
GSMLG.GaoKnowledge.DisasterRecovery.run(System.argv())
