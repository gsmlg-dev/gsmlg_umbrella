defmodule GSMLG.Storage.UploadReservationTest do
  use ExUnit.Case, async: false

  alias GSMLG.Repo
  alias GSMLG.Storage
  alias GSMLG.Storage.{Catalog, StorageFile, TestCatalogClient}

  defmodule ObjectStore do
    def put_file(bucket, key, path, content_type) do
      send(self(), {:put_file, bucket, key, File.read!(path), content_type})
      :ok
    end
  end

  defmodule PausedStore do
    def put_file(_bucket, key, _path, _type) do
      send(Process.get(:observer), {:transferring, self(), key, Repo.checked_out?()})

      receive do
        {:resume, result} -> result
      after
        10_000 -> raise "test transfer was not released"
      end
    end
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    TestCatalogClient.setup!()

    directory =
      Path.join(System.tmp_dir!(), "storage-reservation-#{System.unique_integer([:positive])}")

    old_directory = Application.get_env(:gsmlg_storage, :upload_reservation_dir)
    Application.put_env(:gsmlg_storage, :upload_reservation_dir, directory)

    on_exit(fn ->
      File.rm_rf(directory)

      if old_directory,
        do: Application.put_env(:gsmlg_storage, :upload_reservation_dir, old_directory),
        else: Application.delete_env(:gsmlg_storage, :upload_reservation_dir)
    end)

    :ok
  end

  test "durably reserves, bounded-streams, rehashes Markdown, and finalizes storage" do
    content = "# Browser report\n"

    attrs = %{
      filename: "report.md",
      content_type: "text/markdown",
      size: byte_size(content),
      checksum: sha256(content),
      expires_at: DateTime.add(DateTime.utc_now(), 300, :second)
    }

    assert {:ok, %StorageFile{status: "processing"} = reservation} =
             Storage.prepare_upload("browser", "browser_artifact", attrs,
               max_bytes: byte_size(content)
             )

    assert {:ok, %StorageFile{status: "processing", id: id}} = Catalog.fetch(reservation.id)
    assert id == reservation.id
    assert Repo.get(StorageFile, reservation.id) == nil
    assert :ok = Storage.write_upload(reservation.id, "# Browser ")
    assert :ok = Storage.write_upload(reservation.id, "report\n")

    assert {:ok, %StorageFile{status: "active"}} =
             Storage.finalize_upload(reservation.id, s3_client: ObjectStore)

    assert_received {:put_file, _bucket, _key, ^content, "text/markdown"}
    assert %StorageFile{status: "active"} = Storage.get(reservation.id)
    assert Repo.get(StorageFile, reservation.id) == nil
  end

  test "rejects overflow and integrity mismatch while retaining a recoverable deleted reservation" do
    content = "{}"

    attrs = %{
      filename: "report.json",
      content_type: "application/json",
      size: byte_size(content),
      checksum: sha256(content),
      expires_at: DateTime.add(DateTime.utc_now(), 300, :second)
    }

    {:ok, reservation} =
      Storage.prepare_upload("browser", "browser_artifact", attrs, max_bytes: 10)

    assert {:error, :upload_too_large} = Storage.write_upload(reservation.id, "toolong")
    assert :ok = Storage.write_upload(reservation.id, "[]")

    assert {:error, :upload_integrity_failed} =
             Storage.finalize_upload(reservation.id, s3_client: ObjectStore)

    assert {:ok, %StorageFile{status: "deleted"}} = Storage.reject_upload(reservation.id)
    assert {:ok, %StorageFile{status: "deleted"}} = Catalog.fetch(reservation.id)
    assert Repo.get(StorageFile, reservation.id) == nil
    refute_received {:put_file, _, _, _, _}
  end

  test "finalizes UTF-8 CSV whose sampled header ends within a character" do
    content = String.duplicate("a", 4095) <> "中,value\n"
    refute String.valid?(binary_part(content, 0, 4096))

    reservation = reserve_csv(content)
    assert :ok = Storage.write_upload(reservation.id, content)

    assert {:ok, %StorageFile{status: "active", content_type: "text/csv"}} =
             Storage.finalize_upload(reservation.id, s3_client: ObjectStore)

    assert_received {:put_file, _, _, ^content, "text/csv"}
  end

  test "rejects invalid UTF-8 beyond the sampled header despite matching size and checksum" do
    for suffix <- [<<0xFF>>, <<0xE4, 0xB8>>, <<0>>, <<0x01>>] do
      content = String.duplicate("a", 4096) <> suffix
      reservation = reserve_csv(content)
      assert :ok = Storage.write_upload(reservation.id, content)

      assert {:error, :upload_integrity_failed} =
               Storage.finalize_upload(reservation.id, s3_client: ObjectStore)

      refute_received {:put_file, _, _, _, _}
      assert {:ok, %{status: "deleted"}} = Storage.reject_upload(reservation)
    end
  end

  describe "single-use upload claims" do
    setup do
      # Advisory locks need a real transaction boundary, independent of the sandbox.
      pool = start_supervised!({Repo, name: nil, pool: DBConnection.ConnectionPool, pool_size: 2})
      Repo.put_dynamic_repo(pool)
      :ok
    end

    test "two slow payload PUTs leave both connections available and prevent duplicate PUTs" do
      first = staged()
      second = staged()
      a = pause_transfer(first)
      b = pause_transfer(second)

      assert %{rows: [[1]]} = Repo.query!("SELECT 1", [], timeout: 1_000)
      assert {:error, :upload_already_claimed} = Storage.finalize_upload(first.id)
      assert {:error, _} = Storage.write_upload(first.id, "")
      assert {:ok, %{status: "active"} = active} = resume(a)
      refute Map.has_key?(active.metadata, "upload_claim")
      refute Map.has_key?(active.metadata, "upload_backend_id")
      assert {:ok, %{status: "active"}} = resume(b)
      assert {:error, :upload_already_claimed} = Storage.finalize_upload(first.id)
    end

    test "a late transfer cannot publish a cancelled reservation or affect its replacement" do
      old = staged()
      task = pause_transfer(old)
      assert {:ok, %{status: "deleted"}} = Storage.reject_upload(old)
      dir = Application.fetch_env!(:gsmlg_storage, :upload_reservation_dir)
      assert File.exists?(Path.join(dir, old.id))

      fresh = staged()
      refute old.s3_key == fresh.s3_key
      assert {:ok, active} = Storage.finalize_upload(fresh.id, s3_client: ObjectStore)
      assert {:error, :invalid_upload_reservation} = resume(task)
      refute File.exists?(Path.join(dir, old.id))
      assert %{status: "deleted"} = Storage.get(old.id)
      assert Storage.get_active(fresh.id) == active
    end

    test "expiry and a changed claim both prevent late publication" do
      expired = staged()
      task = pause_transfer(expired)
      expire(expired)
      assert {:error, :upload_expired} = resume(task)
      assert {:ok, %{status: "deleted"}} = Storage.recover_upload(expired)

      stale = staged()
      task = pause_transfer(stale)

      TestCatalogClient.mutate_manifest!(stale.id, fn data ->
        put_in(data, ["metadata", "upload_claim"], Ecto.UUID.generate())
      end)

      assert {:error, :invalid_upload_reservation} = resume(task)
      assert %{status: "processing"} = Storage.get(stale.id)
      assert {:ok, %{status: "deleted"}} = Storage.reject_upload(stale)
    end

    test "a backend switch before or during transfer leaves attempts recoverable" do
      unclaimed = staged()
      file = staged()
      task = pause_transfer(file)
      Application.put_env(:gsmlg_storage, :s3_access_key_id, "rotated-test-key")

      assert {:error, :upload_unavailable} =
               Storage.finalize_upload(unclaimed.id, s3_client: ObjectStore)

      refute_received {:put_file, _, _, _, _}
      assert {:error, :upload_unavailable} = resume(task)
      assert %{status: "processing"} = Storage.get(file.id)
      Application.put_env(:gsmlg_storage, :s3_access_key_id, "test-key")
      assert {:ok, %{status: "deleted"}} = Storage.reject_upload(file)
      assert {:ok, %{status: "deleted"}} = Storage.reject_upload(unclaimed)
    end

    test "failed and interrupted transfers cannot be replayed and remain recoverable" do
      failed = staged()
      assert {:error, :upload_unavailable} = resume(pause_transfer(failed), {:error, :timeout})
      assert {:error, :upload_already_claimed} = Storage.finalize_upload(failed.id)
      assert {:ok, %{status: "deleted"}} = Storage.reject_upload(failed)

      interrupted = staged()
      task = pause_transfer(interrupted)
      Process.unlink(task.pid)
      Process.exit(task.pid, :kill)
      assert_receive {:DOWN, _, :process, _, :killed}, 2_000
      assert {:error, :upload_already_claimed} = Storage.finalize_upload(interrupted.id)
      expire(interrupted)
      assert {:ok, %{status: "deleted"}} = Storage.recover_upload(interrupted)
    end
  end

  defp staged do
    file = reserve_csv("a,b")
    :ok = Storage.write_upload(file.id, "a,b")
    file
  end

  defp pause_transfer(file) do
    observer = self()
    pool = Repo.get_dynamic_repo()

    task =
      Task.async(fn ->
        Process.put(:observer, observer)
        Repo.put_dynamic_repo(pool)
        Storage.finalize_upload(file.id, s3_client: PausedStore)
      end)

    pid = task.pid
    key = file.s3_key
    assert_receive {:transferring, ^pid, ^key, false}, 2_000
    task
  end

  defp resume(task, result \\ :ok) do
    send(task.pid, {:resume, result})
    Task.await(task)
  end

  defp expire(file) do
    past = DateTime.add(DateTime.utc_now(), -1, :second)

    TestCatalogClient.mutate_manifest!(file.id, fn data ->
      put_in(data, ["metadata", "upload_expires_at"], DateTime.to_iso8601(past))
    end)
  end

  defp reserve_csv(content) do
    attrs = %{
      filename: "report.csv",
      content_type: "text/csv",
      size: byte_size(content),
      checksum: sha256(content),
      expires_at: DateTime.add(DateTime.utc_now(), 300, :second)
    }

    {:ok, reservation} =
      Storage.prepare_upload("documents", "attachment", attrs, max_bytes: byte_size(content))

    reservation
  end

  defp sha256(content), do: :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
end
