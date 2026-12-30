# Run in a fresh VM with an empty disposable PostgreSQL database, e.g.
# POSTGRES_DB=storage_acceptance MIX_ENV=test SKIP_SANDBOX_POOL=true \
#   mix run --no-start scripts/test/storage_uploads.exs
# Use a dedicated, quota-controlled TMPDIR and PLUG_TMPDIR, with at least 512 MiB
# free. Set STORAGE_LARGE_MIB=128, 512 or 5120 only with extra space for staging,
# multipart objects and ESS metadata. STORAGE_LOAD=1 enables four simultaneous
# 32 MiB uploads and Linux resource sampling. See docs/storage/upload-load.md.
ExUnit.start(seed: 0)

if System.get_env("STORAGE_LOAD") == "single" do
  ExUnit.configure(exclude: [:test], include: [:single])
end

defmodule GSMLG.Storage.UploadAcceptance do
  use ExUnit.Case, async: false

  alias ExStorageService.IAM
  alias ExStorageService.Metadata.FilesystemNamespace
  alias ExStorageServiceSdk, as: S3
  alias GSMLG.{Repo, Storage}
  alias GSMLG.GaoKnowledge.Backup
  alias GSMLG.Storage.{Catalog, EmbeddedESS.Host, S3Client, UploadDisk, UploadSlots, UploadSource}

  @chunk 65_536
  @mib 1_048_576
  @part 5 * @mib
  @slots 4
  @load System.get_env("STORAGE_LOAD")

  setup_all do
    assert Mix.env() == :test
    assert Repo.config()[:database] == "storage_acceptance"
    Logger.configure(level: :warning)
    root = Path.join(System.tmp_dir!(), "storage-#{Ecto.UUID.generate()}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)

    on_exit(fn ->
      Enum.each([:ex_storage_service_s3, :ex_storage_service, :concord], &Application.stop/1)
      File.rm_rf!(root)
    end)

    configure(root)

    for app <- [:postgrex, :ecto_sql, :plug, :ex_storage_service_sdk] do
      {:ok, _} = Application.ensure_all_started(app)
    end

    start_supervised!({Repo, pool_size: 2, pool: DBConnection.ConnectionPool})
    host = start_supervised!({Host, %{listener_ip: "127.0.0.1", listener_port: 0}})
    {_, listener, _, _} = List.keyfind(Supervisor.which_children(host), {Gaoxy.HTTP, :http}, 0)
    %{local: {:ok, {{127, 0, 0, 1}, port}}} = Gaoxy.info(listener, :http)
    {:ok, %{id: user}} = IAM.User.create_user("upload-check")

    {:ok, %{id: policy}} =
      IAM.Policy.create_policy("upload-check", IAM.Policy.full_access_statements())

    :ok = IAM.Policy.attach_policy(user, policy)
    {:ok, key} = IAM.AccessKey.create_access_key(user)

    Application.put_all_env(
      gsmlg_storage: [
        s3_endpoint: "http://127.0.0.1:#{port}",
        s3_bucket: "storage-#{Ecto.UUID.generate()}",
        s3_access_key_id: key.access_key_id,
        s3_secret_access_key: key.secret_access_key,
        s3_region: "us-east-1",
        upload_slots: %{transfer: @slots}
      ]
    )

    {:ok, backend} = S3Client.capture_backend()
    {:ok, _} = S3.call(backend.client, "CreateBucket", %{"Bucket" => backend.bucket})
    %{backend: backend, root: root}
  end

  setup %{root: root} do
    directory = Path.join(root, Ecto.UUID.generate())
    Application.put_env(:gsmlg_storage, :upload_staging_dir, Path.join(directory, "stage"))

    Application.put_env(
      :gsmlg_storage,
      :upload_reservation_dir,
      Path.join(directory, "reservations")
    )

    start_supervised!(UploadSlots)
    start_supervised!(UploadDisk)
    :ok
  end

  @tag :single
  @tag timeout: 3_600_000
  test "signed uploads survive stream readback at the multipart boundary", ctx do
    if @load == "single" do
      event = [:gsmlg, :storage, :upload_part]
      :ok = :telemetry.attach(__MODULE__, event, &__MODULE__.report_part/4, nil)
      on_exit(fn -> :telemetry.detach(__MODULE__) end)
    end

    extra =
      case System.get_env("STORAGE_LARGE_MIB") do
        nil -> []
        size when size in ["128", "512", "5120"] -> [String.to_integer(size) * @mib]
      end

    sizes = [@part - 1, @part, @part + 1, 32 * @mib] ++ extra
    sizes = if @load == "single", do: [List.last(sizes)], else: sizes

    for size <- sizes do
      sparse = size >= 32 * @mib and System.get_env("STORAGE_SPARSE") == "1"

      run = fn ->
        if sparse, do: sparse_roundtrip(ctx, size), else: roundtrip(ctx.backend, size, 1)
      end

      {us, :ok} = measure(ctx.root, fn -> :timer.tc(run) end)

      IO.puts(
        "storage bytes=#{size} sparse=#{sparse} part_bytes=#{UploadSource.part_size(size)} " <>
          "roundtrip_ms=#{div(us, 1000)}"
      )
    end
  end

  test "signed range reads are pinned to the original object", %{backend: backend} do
    %{client: client, bucket: bucket} = backend
    key = "conditional-#{Ecto.UUID.generate()}"
    assert {:ok, _} = S3.put_object(client, bucket, key, "abcdef")

    try do
      assert {:ok, %{etag: etag}} = S3Client.head_object(backend, key)
      assert is_binary(etag)
      input = %{"Range" => "bytes=2-5", "IfMatch" => etag}

      assert {:ok, %{status: 206, body: "cdef", headers: headers}} =
               S3.get_object(client, bucket, key, input)

      assert {"etag", etag} in headers
      assert {"content-range", "bytes 2-5/6"} in headers
      assert {:ok, _} = S3.put_object(client, bucket, key, "ghijkl")
      assert {:error, %{http_status: 412}} = S3.get_object(client, bucket, key, input)
    after
      assert {:ok, _} = S3.delete_object(client, bucket, key)
    end
  end

  test "oversize stream is never pulled", ctx do
    {:ok, before} = S3Client.list_objects(ctx.backend)
    size = Storage.max_file_size() + 1
    reject = Stream.repeatedly(fn -> flunk("read an over-limit stream") end)
    assert {:error, {:file_too_large, ^size, _}} = upload(size, reject)
    assert {:ok, ^before} = S3Client.list_objects(ctx.backend)
  end

  test "quota rejects before the first byte and releases after success", ctx do
    key = :upload_disk_bytes
    previous = Application.fetch_env(:gsmlg_storage, key)

    on_exit(fn ->
      case previous do
        :error -> Application.delete_env(:gsmlg_storage, key)
        {:ok, limit} -> Application.put_env(:gsmlg_storage, key, limit)
      end
    end)

    Application.put_env(:gsmlg_storage, key, @mib)
    {:ok, before} = S3Client.list_objects(ctx.backend)
    reject = Stream.repeatedly(fn -> flunk("read a rejected stream") end)
    assert {:error, :upload_capacity} = upload(@mib + 1, reject)
    assert {:ok, ^before} = S3Client.list_objects(ctx.backend)
    roundtrip(ctx.backend, @mib, 12)
    assert UploadDisk.stats().devices == %{}
  end

  test "recovered Browser reservation publishes once across concurrent finalizers", ctx do
    bytes = :binary.copy("x", @chunk)
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    attrs = %{
      filename: "report.txt",
      content_type: "text/plain",
      size: @chunk,
      checksum: digest,
      expires_at: DateTime.add(DateTime.utc_now(), 120, :second)
    }

    assert {:ok, reservation} = Storage.prepare_upload("browser", "browser_artifact", attrs)
    assert :ok = Storage.write_upload(reservation.id, bytes)
    :ok = stop_supervised(UploadDisk)
    start_supervised!(UploadDisk)
    assert [%{reserved: @chunk, written: @chunk}] = Map.values(UploadDisk.stats().devices)

    results =
      for _ <- 1..2 do
        Task.async(fn -> Storage.finalize_upload(reservation.id) end)
      end
      |> Task.await_many(30_000)

    assert {:error, :upload_already_claimed} in results
    assert Enum.any?(results, &match?({:ok, %{status: "active", checksum: ^digest}}, &1))
    assert UploadDisk.stats().devices == %{}
    verify(ctx.backend, reservation.id, @chunk, digest)
  end

  test "a disconnected producer leaves no stage, slot or published object", ctx do
    owner = self()
    {:ok, before} = S3Client.list_objects(ctx.backend)

    input =
      Stream.map(0..(@part - 1)//@chunk, fn offset ->
        if offset == @mib do
          send(owner, :staged)
          Process.sleep(:infinity)
        end

        :binary.copy("x", @chunk)
      end)

    producer = Task.async(fn -> upload(@part, input) end)
    assert_receive :staged, 5_000
    assert [%{reserved: @part, written: @mib}] = Map.values(UploadDisk.stats().devices)
    assert transfers() == 1
    assert nil == Task.shutdown(producer, :brutal_kill)

    # Registry and UploadDisk each observe the owner's exit asynchronously.
    assert Enum.any?(1..100, fn _ ->
             Process.sleep(10)
             transfers() == 0 and UploadDisk.stats().devices == %{}
           end)

    assert File.ls!(Application.fetch_env!(:gsmlg_storage, :upload_staging_dir)) == []
    assert {:ok, ^before} = S3Client.list_objects(ctx.backend)
    roundtrip(ctx.backend, @mib, 14)
  end

  @tag timeout: 300_000
  test "saturation rejects before staging and the next upload succeeds", ctx do
    size = if @load == "1", do: 32 * @mib, else: @mib
    measure(ctx.root, fn -> saturate(ctx.backend, size) end)
    roundtrip(ctx.backend, @mib, 11)
  end

  defp saturate(backend, size) do
    owner = self()

    holders =
      for id <- 1..@slots do
        Task.async(fn ->
          wait = fn ->
            send(owner, {:ready, self()})

            receive do
              :resume -> :ok
            after
              10_000 -> flunk("barrier timed out")
            end
          end

          file = publish(size, id + 20, wait)
          {System.monotonic_time(:microsecond), file}
        end)
      end

    for %{pid: pid} <- holders, do: assert_receive({:ready, ^pid}, 5000)
    reject = Stream.repeatedly(fn -> flunk("read a rejected stream") end)

    assert [%{reserved: reserved, count: @slots, written: 0}] =
             Map.values(UploadDisk.stats().devices)

    assert reserved == @slots * size
    assert transfers() == @slots
    denied = for _ <- 1..(10 - @slots), do: Task.async(fn -> upload(size, reject) end)
    assert Task.await_many(denied) == List.duplicate({:error, :upload_busy}, 10 - @slots)
    start = System.monotonic_time(:microsecond)
    for %{pid: pid} <- holders, do: send(pid, :resume)
    results = Task.await_many(holders, 180_000)
    assert transfers() == 0
    assert UploadDisk.stats().devices == %{}

    readers = String.to_integer(System.get_env("STORAGE_READERS", "1"))
    assert readers in 1..@slots
    times = Enum.sort(for {done, _} <- results, do: done - start)
    report(times, reserved, length(denied), readers)
    check = fn {_, file} -> verify(backend, file.id, size, file.checksum) end

    results
    |> Task.async_stream(check, max_concurrency: readers, timeout: 90_000)
    |> Enum.each(fn result -> assert result == {:ok, :ok} end)
  end

  defp report(times, reserved, rejected, readers) do
    rate = Float.round(reserved * 1_000_000 / (@mib * List.last(times)), 2)

    IO.puts(
      "storage slots=#{@slots} rejected=#{rejected} reserved_bytes=#{reserved} " <>
        "publish_p50_ms=#{percentile(times, 50)} publish_p95_ms=#{percentile(times, 95)} " <>
        "aggregate_mib_s=#{rate} readers=#{readers}"
    )
  end

  def report_part(_, %{duration_ms: elapsed, bytes: bytes}, %{number: n, result: result}, _) do
    IO.puts("storage part=#{n} bytes=#{bytes} result=#{result} elapsed_ms=#{elapsed}")
  end

  defp percentile(times, p), do: div(Enum.at(times, div(p * length(times) - 1, 100)), 1000)

  defp transfers,
    do: Enum.count(1..@slots, &(Registry.lookup(UploadSlots, {:transfer, &1}) != []))

  @tag timeout: 120_000
  test "a separate knowledge backup verifies and restores while storage accepts uploads", ctx do
    client = ctx.backend.client

    [source, target] =
      bundles =
      for name <- ["source", "target"] do
        bucket = "#{name}-#{Ecto.UUID.generate()}"
        :ok = FilesystemNamespace.enable(bucket, directories: [])
        {:ok, _} = S3.call(client, "CreateBucket", %{"Bucket" => bucket})
        %{id: bucket, bucket: bucket, prefix: ""}
      end

    Application.put_env(:gsmlg_gao_knowledge, :settings, %{
      enabled: true,
      bundles: bundles,
      data_root: ctx.root
    })

    store = %{bucket: "backup-#{Ecto.UUID.generate()}", prefix: "snapshot", client: client}
    {:ok, _} = S3.call(client, "CreateBucket", %{"Bucket" => store.bucket})
    note = :binary.copy("static note\n", 2048)
    {:ok, _} = S3.put_object(client, source.bucket, "note.md", note)
    owner = self()

    export =
      Task.async(fn ->
        Backup.export(source.id, store, fn
          0, 1 ->
            send(owner, :export_ready)
            assert_receive :upload_ready, 10_000

          _, _ ->
            :ok
        end)
      end)

    assert_receive :export_ready, 10_000
    roundtrip(ctx.backend, @mib, 13, fn -> send(export.pid, :upload_ready) end)
    assert {:ok, %{id: id, files: 1}} = Task.await(export, 60_000)
    assert {:ok, %{id: ^id}} = Backup.verify(store, id)
    assert {:ok, %{written: 1, reused: 0}} = Backup.restore(target.id, store, id)
    assert {:ok, %{written: 0, reused: 1}} = Backup.restore(target.id, store, id)
    assert {:ok, %{body: ^note}} = S3.get_object(client, target.bucket, "note.md")
  end

  defp roundtrip(backend, size, id, wait \\ fn -> :ok end) do
    file = publish(size, id, wait)
    verify(backend, file.id, size, file.checksum)
  end

  # Keep first and last parts unique. Alternating interior parts let LocalCAS
  # reuse blobs while the S3 client still sends the complete signed stream.
  defp sparse_roundtrip(ctx, size) do
    path = Path.join(ctx.root, "sparse-#{size}.bin")
    part = UploadSource.part_size(size)

    File.open!(path, [:write, :exclusive, :raw, :binary], fn io ->
      Enum.each(0..(size - 1)//part, fn offset ->
        marker =
          if offset == 0 or offset + part >= size,
            do: offset,
            else: 1 + rem(div(offset, part), 2)

        :ok = :file.pwrite(io, offset, <<size::64, marker::64>>)
      end)

      :ok = :file.pwrite(io, size - 1, <<0>>)
    end)

    digest = digest(File.stream!(path, @chunk))

    assert {:ok, %{status: "active", checksum: ^digest, size: ^size} = file} =
             Storage.upload(path, "test", "attachment")

    File.rm!(path)
    verify(ctx.backend, file.id, size, digest)
  end

  defp publish(size, id, wait) do
    chunks =
      Stream.map(0..(size - 1)//@chunk, fn offset ->
        block = :crypto.hash(:sha256, <<id, offset::64>>)
        n = min(@chunk, size - offset)
        binary_part(:binary.copy(block, div(@chunk, 32)), 0, n)
      end)

    digest = digest(chunks)

    input =
      Stream.transform(chunks, false, fn chunk, ready ->
        unless ready, do: wait.()
        {[chunk], true}
      end)

    assert {:ok, %{status: "active", checksum: ^digest, size: ^size} = file} = upload(size, input)

    file
  end

  defp verify(backend, id, size, digest) do
    assert {:ok, %{status: "active", checksum: ^digest, size: ^size, s3_key: key}} =
             Catalog.fetch(id)

    start = fn 200, ^size, nil -> :crypto.hash_init(:sha256) end
    write = fn hash, bytes -> {:ok, :crypto.hash_update(hash, bytes)} end

    assert {:ok, hash} =
             S3Client.stream_object(backend, key, size, :full, start, write, resume: true)

    assert hex(hash) == digest
    :ok
  end

  defp digest(chunks),
    do: Enum.reduce(chunks, :crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1)) |> hex()

  defp hex(hash), do: Base.encode16(:crypto.hash_final(hash), case: :lower)

  defp upload(size, chunks),
    do: Storage.upload({:stream, "check.bin", size, chunks}, "test", "attachment")

  defp measure(root, fun) do
    if @load in ["1", "single"] do
      sampler = Task.async(fn -> sample(root, 0, 0, 0) end)

      try do
        fun.()
      after
        send(sampler.pid, :stop)
        Task.await(sampler, 10_000)
      end
    else
      fun.()
    end
  end

  defp sample(root, rss, binaries, disk) do
    [_, kb] = Regex.run(~r/VmRSS:\s+(\d+)/, File.read!("/proc/self/status"))
    # Staging files can disappear while du walks the directory.
    sample = System.cmd("du", ["-sk", root], stderr_to_stdout: true)
    rss = max(rss, String.to_integer(kb))
    binaries = max(binaries, :erlang.memory(:binary))

    disk =
      case sample do
        {usage, 0} -> max(disk, elem(Integer.parse(usage), 0))
        {_, _} -> disk
      end

    receive do
      :stop ->
        assert disk > 0, "could not measure the test root"
        IO.puts("storage rss_kib=#{rss} binary_bytes=#{binaries} root_kib=#{disk}")
    after
      150 -> sample(root, rss, binaries, disk)
    end
  end

  defp configure(root) do
    metadata = Path.join(root, "metadata")

    Application.put_all_env(
      concord: [
        data_dir: metadata,
        cluster_enabled: true,
        clustering: false,
        vsr: [
          group_id: :upload_check,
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
