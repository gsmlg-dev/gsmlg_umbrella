defmodule GSMLG.Storage.UploadDiskTest do
  use ExUnit.Case, async: false

  alias GSMLG.Storage
  alias GSMLG.Storage.{ImageProcessor, TestCatalogClient, UploadDisk, UploadSource}

  @moduletag :tmp_dir
  setup %{tmp_dir: root} do
    keys = [
      :upload_disk_bytes,
      :upload_disk_min_free_bytes,
      :upload_staging_dir,
      :upload_reservation_dir
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:gsmlg_storage, &1)})
    stage = Path.join(root, "stage")
    browser = Path.join(root, "browser")
    Application.put_env(:gsmlg_storage, :upload_staging_dir, stage)
    Application.put_env(:gsmlg_storage, :upload_reservation_dir, browser)
    Application.put_env(:gsmlg_storage, :upload_disk_min_free_bytes, 0)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, :error} -> Application.delete_env(:gsmlg_storage, key)
        {key, {:ok, val}} -> Application.put_env(:gsmlg_storage, key, val)
      end)
    end)

    device = File.stat!(root).major_device
    baseline = reserved(device)
    Application.put_env(:gsmlg_storage, :upload_disk_bytes, baseline + 10)
    %{stage: stage, browser: browser, device: device, baseline: baseline}
  end

  test "concurrent stages on one device cannot overcommit a byte", ctx do
    observer = self()

    tasks =
      for _ <- 1..8 do
        Task.async(fn ->
          result = UploadDisk.create(5)
          send(observer, {:result, result})

          receive do
            :release -> :ok
          end
        end)
      end

    results =
      for _ <- tasks do
        assert_receive {:result, result}, 5_000
        result
      end

    assert Enum.count(results, &match?({:ok, _}, &1)) == 2
    assert Enum.count(results, &(&1 == {:error, :upload_capacity})) == 6
    assert reserved(ctx.device) == ctx.baseline + 10
    assert {:error, :upload_capacity} = UploadDisk.create(1)
    for task <- tasks, do: send(task.pid, :release)
    Task.await_many(tasks)
    await_release(ctx.stage)
    assert reserved(ctx.device) == ctx.baseline
  end

  test "Browser and temporary streams share a budget before any upload or manifest", ctx do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(GSMLG.Repo)
    TestCatalogClient.setup!()

    attrs = %{
      filename: "example.txt",
      content_type: "text/plain",
      size: 6,
      checksum: String.duplicate("a", 64),
      expires_at: DateTime.add(DateTime.utc_now(), 60)
    }

    assert {:error, :upload_too_large} =
             Storage.prepare_upload("browser", "attachment", attrs, max_bytes: 5)

    assert {:ok, file} = Storage.prepare_upload("browser", "attachment", attrs)
    assert :ok = Storage.write_upload(file.id, "hello")
    before = UploadDisk.stats()
    assert before.devices[ctx.device].written >= 5
    assert before.devices[ctx.device].reserved == ctx.baseline + 6

    assert {:ok, path} = UploadDisk.create(4)
    assert {:error, :upload_capacity} = Storage.prepare_upload("browser", "attachment", attrs)
    assert [^file] = TestCatalogClient.files()
    never = Stream.repeatedly(fn -> flunk("stream was read") end)
    assert {:error, :upload_capacity} = UploadSource.with_stream(never, "abc", 1, 1, & &1)
    assert {:error, :upload_capacity} = ImageProcessor.with_thumbnail("unused", [width: 1], & &1)
    assert UploadDisk.stats().rejected >= before.rejected + 3
    :ok = UploadDisk.remove(path)
    assert {:ok, _} = Storage.reject_upload(file)
    assert [] == File.ls!(ctx.browser)
    assert reserved(ctx.device) == ctx.baseline
  end

  test "owner death cleans up and a cancelled reader keeps bytes pinned", ctx do
    owner = self()

    task =
      Task.async(fn ->
        {:ok, path} = UploadDisk.create(10)
        File.write!(path, "abc")
        send(owner, {:ready, path})
        Process.sleep(:infinity)
      end)

    assert_receive {:ready, path}, 2_000

    UploadDisk.hold(path, fn ->
      Task.shutdown(task, :brutal_kill)
      :ok = UploadDisk.remove(path)
      assert File.exists?(path)
      assert {:error, :upload_capacity} = UploadDisk.create(1)
    end)

    refute File.exists?(path)
    assert reserved(ctx.device) == ctx.baseline
    assert_raise RuntimeError, fn -> UploadDisk.temporary(10, fn _ -> raise "stop" end) end
    assert File.ls!(ctx.stage) == []
  end

  test "failed unlink retains the promise until cleanup can retry", ctx do
    {:ok, path} = UploadDisk.create(10)
    File.rm!(path)
    File.mkdir!(path)
    assert {:error, :upload_cleanup_failed} = UploadDisk.remove(path)
    assert {:error, :upload_capacity} = UploadDisk.create(1)
    File.rmdir!(path)
    assert :ok = UploadDisk.remove(path)
    assert reserved(ctx.device) == ctx.baseline
  end

  test "a full volume rejects new files and interrupts a long write before publication", ctx do
    Application.put_env(:gsmlg_storage, :upload_disk_bytes, ctx.baseline + 8_388_608)
    {:ok, path} = UploadDisk.create(4_194_305)

    File.open!(path, [:write, :raw, :binary], fn io ->
      for _ <- 1..64 do
        assert :ok = UploadDisk.write(path, io, :binary.copy("a", 65_536))
      end

      Application.put_env(:gsmlg_storage, :upload_disk_min_free_bytes, 1_000_000_000_000_000)
      assert {:error, :upload_capacity} = UploadDisk.write(path, io, "a")
      assert {:error, :upload_capacity} = UploadDisk.create(1)
    end)

    assert File.stat!(path).size == 4_194_304
    assert :ok = UploadDisk.remove(path)
    assert reserved(ctx.device) == ctx.baseline
  end

  test "recovery keeps a live stage and an unexpired reservation, and removes only owned orphans",
       ctx do
    {:ok, path} = UploadDisk.create(4)
    id = Ecto.UUID.generate()
    :ok = UploadDisk.reserve(id, 6, DateTime.add(DateTime.utc_now(), 60))
    reservation = Path.join(ctx.browser, id)
    File.write!(reservation, "xyz")
    other = Path.join(ctx.stage, "unrelated.txt")
    File.write!(other, "keep")

    for expiry <- [0, 1] do
      orphan = Ecto.UUID.generate()
      File.touch!(Path.join(ctx.stage, orphan))
      File.touch!(Path.join(ctx.stage, ".gsmlg-#{orphan}.3.#{expiry}"))
    end

    {:ok, recovered} = GenServer.start_link(UploadDisk, [])
    stats = GenServer.call(recovered, :stats)
    GenServer.stop(recovered)
    assert %{reserved: 10, written: 3, count: 2} = stats.devices[ctx.device]
    assert File.exists?(path)
    assert File.read!(reservation) == "xyz"
    assert :ok = UploadDisk.remove(path)
    assert :ok = UploadDisk.remove(reservation)
    assert ["unrelated.txt"] == File.ls!(ctx.stage)
  end

  defp reserved(device), do: get_in(UploadDisk.stats(), [:devices, device, :reserved]) || 0

  defp await_release(dir, retries \\ 100) do
    if retries > 0 and File.ls!(dir) != [] do
      Process.sleep(10)
      await_release(dir, retries - 1)
    else
      assert [] == File.ls!(dir)
    end
  end
end
