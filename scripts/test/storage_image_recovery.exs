# Run in a fresh VM with MIX_ENV=test mix run --no-start scripts/test/storage_image_recovery.exs
ExUnit.start(seed: 0)

defmodule GSMLG.Storage.ImageRecoveryAcceptance do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  alias ExStorageService.IAM
  alias ExStorageServiceSdk, as: S3
  alias GSMLG.Storage.{Catalog, EmbeddedESS.Host, ImageAudit, S3Client, StorageFile, UploadSource}

  @chunk 65_536
  @size 8 * @chunk

  setup_all do
    assert Mix.env() == :test

    refute Enum.any?(Application.started_applications(), fn {app, _, _} ->
             app in [:concord, :ex_storage_service, :ex_storage_service_s3, :gsmlg]
           end)

    Logger.configure(level: :warning)
    root = Path.join(System.tmp_dir!(), "storage-image-#{Ecto.UUID.generate()}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)

    on_exit(fn ->
      Enum.each([:ex_storage_service_s3, :ex_storage_service, :concord], &Application.stop/1)
      File.rm_rf!(root)
    end)

    configure(Path.join(root, "ess"))

    for app <- [:plug, :ex_storage_service_sdk] do
      {:ok, _} = Application.ensure_all_started(app)
    end

    host = start_supervised!({Host, %{listener_ip: "127.0.0.1", listener_port: 0}})
    {_, listener, _, _} = List.keyfind(Supervisor.which_children(host), {Gaoxy.HTTP, :http}, 0)
    %{local: {:ok, {{127, 0, 0, 1}, port}}} = Gaoxy.info(listener, :http)
    endpoint = "http://127.0.0.1:#{port}"
    bucket = "images-#{Ecto.UUID.generate()}"
    owner = backend(endpoint, bucket, "image-owner", IAM.Policy.full_access_statements())
    {:ok, _} = S3.call(owner.client, "CreateBucket", %{"Bucket" => bucket})

    {:ok, _} =
      S3.call(owner.client, "PutBucketVersioning", %{
        "Bucket" => bucket,
        "VersioningConfiguration" => %{"Status" => "Enabled"}
      })

    reader =
      backend(endpoint, bucket, "image-reader", [
        %{
          effect: :allow,
          actions: ~w(s3:ListBucket s3:ListBucketVersions s3:GetObject s3:GetObjectVersion),
          resources: ["*"]
        }
      ])

    seed(owner, root)
    %{reader: reader, backup: Path.join(root, "4.png"), endpoint: endpoint}
  end

  test "the cleanup reader resumes an ordered ESS listing by key", %{reader: reader} do
    assert {:ok, [first, second], true} = Catalog.page(reader, nil, 2)
    assert {:ok, [third, fourth], true} = Catalog.page(reader, second, 2)
    assert {:ok, [fifth, sixth], false} = Catalog.page(reader, fourth, 2)

    assert [first, second, third, fourth, fifth, sixth] ==
             Enum.map(1..6, &(".gsmlg-storage/objects/" <> id(&1) <> ".json"))

    assert {:ok, %{id: first_id}} = Catalog.fetch_key(reader, first)
    assert first_id == id(1)
  end

  test "resume a partial page and verify candidates without restoring", ctx do
    reader = ctx.reader

    credentials = %{
      "AWS_ACCESS_KEY_ID" => reader.client.access_key_id,
      "AWS_SECRET_ACCESS_KEY" => reader.client.secret_access_key
    }

    previous = Map.new(credentials, fn {key, _} -> {key, System.get_env(key)} end)

    on_exit(fn ->
      for {key, value} <- previous do
        if value, do: System.put_env(key, value), else: System.delete_env(key)
      end
    end)

    System.put_env(credentials)

    # Retain only the request method. Never trace headers, keys or body bytes.
    session = :trace.session_create(:image_test, self(), [])

    try do
      :trace.process(session, :all, true, [:call, :arity])
      pattern = [{[%{method: :"$1"}, :_], [], [{:message, :"$1"}]}]

      assert 1 ==
               :trace.function(session, {ExStorageServiceS3.Router, :call, 2}, pattern, [:local])

      before = inventory(reader)
      report = check_audit(ctx)
      check_candidates(reader, before, ctx.backup, report)
      assert inventory(reader) == before

      barrier = :trace.delivered(session, :all)
      assert_receive {:trace_delivered, :all, ^barrier}, 5_000
      {:messages, messages} = Process.info(self(), :messages)

      methods =
        for {:trace, _, :call, {ExStorageServiceS3.Router, :call, 2}, method} <- messages,
            do: method

      assert Enum.uniq(methods) |> Enum.sort() == ["GET", "HEAD"]
      IO.puts("ESS read requests #{inspect(Enum.frequencies(methods))}")
    after
      :trace.session_destroy(session)
    end
  end

  defp check_audit(ctx) do
    screened = audit(ctx, [])
    assert %{"screened" => 2, "damaged" => 0} = List.last(screened)["counts"]

    full = audit(ctx, ["--verify-all"])
    assert %{"pages" => 3, "resume" => nil, "counts" => counts} = List.last(full)

    assert %{
             "verified" => 1,
             "risk" => 1,
             "damaged" => 1,
             "missing" => 1,
             "unknown" => 1,
             "skipped" => 1
           } = counts

    assert [
             %{"result" => "risk", "evidence" => clues},
             %{"result" => "damaged", "evidence" => ["checksum_mismatch"]},
             %{"result" => "missing", "evidence" => ["not_found"]},
             %{"result" => "unknown", "evidence" => ["no_checksum"]}
           ] = findings(full)

    assert Enum.sort(clues) == ~w(checksum_match legacy_key shared_key)

    # Simulate interruption after the first finding of page 2, before its checkpoint.
    partial =
      capture_io(fn ->
        emit = fn event ->
          IO.puts(JSON.encode!(event))
          if event[:result] == :damaged, do: throw(:interrupted)
        end

        assert catch_throw(
                 ImageAudit.scan(ctx.reader, emit, page_size: 2, pause_ms: 0, verify_all: true)
               ) == :interrupted
      end)
      |> events()

    assert [
             _,
             %{"event" => "page", "resume" => cursor, "counts" => completed},
             %{"result" => "damaged"}
           ] = partial

    assert is_binary(cursor)
    reject = fn _ -> flunk("unexpected event for incompatible verification mode") end
    assert {:error, :invalid_resume} = ImageAudit.scan(ctx.reader, reject, resume: cursor)
    resumed = audit(ctx, ["--verify-all", "--resume", cursor])
    assert %{"pages" => 2, "resume" => nil, "counts" => tail} = List.last(resumed)
    assert Map.merge(completed, tail, fn _, a, b -> a + b end) == counts
    assert List.last(partial) == hd(resumed)
    joined = findings(partial ++ resumed)
    assert length(joined) == 5
    unique = Enum.uniq_by(joined, & &1["ref"])
    assert unique == findings(full)
    Map.new(unique, &{&1["ref"], &1["result"]})
  end

  defp audit(ctx, args) do
    opts = [
      "--endpoint",
      ctx.endpoint,
      "--bucket",
      ctx.reader.bucket,
      "--page-size",
      "2",
      "--pause-ms",
      "0"
    ]

    capture_io(fn -> :ok = Mix.Tasks.Storage.AuditImages.run(opts ++ args) end) |> events()
  end

  defp events(output), do: output |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
  defp findings(events), do: Enum.filter(events, &(&1["event"] == "finding"))

  defp inventory(reader) do
    # All fixture versions fit in one page. A partial comparison must fail.
    assert {:ok, %{"IsTruncated" => false} = page} =
             S3.call(reader.client, "ListObjectVersions", %{"Bucket" => reader.bucket})

    page
  end

  defp check_candidates(reader, inventory, backup, report) do
    {:ok, damaged} = Catalog.fetch(id(3), backend: reader)
    {:ok, missing} = Catalog.fetch(id(4), backend: reader)
    assert report[ref_for(damaged)] == "damaged"
    assert report[ref_for(missing)] == "missing"
    versions = Enum.filter(inventory["Versions"], &(&1["Key"] == damaged.s3_key))
    assert [%{"IsLatest" => true} = current, %{"IsLatest" => false} = original] = versions
    refute version_digest(reader, current) == {damaged.size, damaged.checksum}
    assert version_digest(reader, original) == {damaged.size, damaged.checksum}

    refute Enum.any?(inventory["Versions"], &(&1["Key"] == missing.s3_key))

    candidate =
      File.stream!(backup, @chunk) |> Enum.reduce(hash_init(), &hash_chunk/2) |> digest()

    refute candidate == {damaged.size, damaged.checksum}
    assert candidate == {missing.size, missing.checksum}
  end

  defp ref_for(file) do
    :crypto.hash(:sha256, ".gsmlg-storage/objects/#{file.id}.json")
    |> Base.encode16(case: :lower)
  end

  defp version_digest(%{client: client, bucket: bucket}, %{"Key" => key, "VersionId" => version}) do
    {:ok, response} = S3.get_object_stream(client, bucket, key, %{"VersionId" => version})
    reducer = fn chunk, state -> {:ok, hash_chunk(chunk, state)} end
    {:ok, state, _} = client.transport.consume(response, hash_init(), reducer, timeout: 60_000)
    assert response.status == 200
    assert {"x-amz-version-id", version} in response.headers
    digest(state)
  end

  defp hash_init, do: {0, :crypto.hash_init(:sha256)}
  defp hash_chunk(bytes, {n, hash}), do: {n + byte_size(bytes), :crypto.hash_update(hash, bytes)}
  defp digest({n, hash}), do: {n, Base.encode16(:crypto.hash_final(hash), case: :lower)}

  # Ordered UUIDs make page boundaries deterministic. Synthetic bytes test
  # object integrity independently of image decoding or thumbnail generation.
  defp id(n), do: Ecto.UUID.load!(<<n::128>>)

  defp seed(owner, root) do
    for n <- 1..6 do
      key = if n == 2, do: "images/legacy.", else: "images/#{n}.png"
      checksum = fixture(owner, root, n, key)

      file = %StorageFile{
        id: id(n),
        tenant: "test",
        type: "image",
        filename: "#{n}.png",
        s3_key: key,
        content_type: "image/png",
        size: @size,
        checksum: if(n != 5, do: checksum),
        variants: if(n == 2, do: %{"thumb" => %{"s3_key" => key}}, else: %{}),
        status: if(n == 6, do: "deleted", else: "active")
      }

      {:ok, _} = Catalog.save(file, backend: owner, client: S3Client)
      if n == 3, do: fixture(owner, root, 7, key)
    end
  end

  defp fixture(owner, root, n, key) do
    path = Path.join(root, "#{n}.png")

    for i <- 1..div(@size, @chunk),
        into: File.stream!(path),
        do: :binary.copy(<<n, i>>, div(@chunk, 2))

    UploadSource.with_file(path, Path.basename(path), @size, fn source ->
      unless n == 4, do: :ok = S3Client.put_source(owner, key, source, "image/png")
      source.checksum
    end)
  end

  defp backend(endpoint, bucket, name, statements) do
    {:ok, %{id: user}} = IAM.User.create_user(name)
    {:ok, %{id: policy}} = IAM.Policy.create_policy(name, statements)
    :ok = IAM.Policy.attach_policy(user, policy)
    {:ok, key} = IAM.AccessKey.create_access_key(user)

    {:ok, backend} =
      S3Client.capture_backend(
        s3_endpoint: endpoint,
        s3_bucket: bucket,
        s3_access_key_id: key.access_key_id,
        s3_secret_access_key: key.secret_access_key
      )

    backend
  end

  defp configure(root) do
    metadata = Path.join(root, "metadata")

    Application.put_all_env(
      concord: [
        data_dir: metadata,
        cluster_enabled: true,
        clustering: false,
        vsr: [
          group_id: :image_check,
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
  end
end
