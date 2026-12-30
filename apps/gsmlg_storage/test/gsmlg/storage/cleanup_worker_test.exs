defmodule GSMLG.Storage.CleanupWorkerTest do
  use ExUnit.Case, async: false

  alias GSMLG.Repo
  alias GSMLG.Storage
  alias GSMLG.Storage.{CleanupWorker, StorageFile, TestCatalogClient}

  defmodule PayloadStub do
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    get "/*path" do
      send(
        Application.fetch_env!(:gsmlg_storage, :cleanup_test_pid),
        {:variant_read, conn.request_path}
      )

      send_resp(conn, 200, "image payload")
    end
  end

  # Generate only the requested page, even for a million-entry catalog.
  defmodule GeneratedCatalog do
    @prefix ".gsmlg-storage/objects/"
    def list_keys(_, @prefix, after_key, 50) do
      first = if after_key, do: integer(after_key) + 1, else: 1
      send(self(), {:page, first})

      case Process.get({__MODULE__, first}) do
        nil ->
          last = min(first + 49, 1_000_000)
          keys = for n <- first..last//1, do: @prefix <> id(n) <> ".json"
          {:ok, keys, last < 1_000_000}

        result ->
          result
      end
    end

    def get_object(_, key) do
      Process.put(:reads, Process.get(:reads, 0) + 1)

      {:ok,
       JSON.encode!(%{
         version: 1,
         id: id(integer(key)),
         tenant: "test",
         type: "attachment",
         s3_key: "files/data",
         filename: "item.txt",
         content_type: "text/plain",
         size: 4,
         status: "active",
         metadata: %{},
         variants: %{},
         inserted_at: "2026-01-01T00:00:00Z",
         updated_at: "2026-01-01T00:00:00Z"
       })}
    end

    defp id(n), do: "00000000-0000-4000-8000-" <> String.pad_leading(to_string(n), 12, "0")

    defp integer(@prefix <> <<_::binary-size(24), n::binary-size(12), ".json">>),
      do: String.to_integer(n)
  end

  defmodule FailedCatalogClient do
    def list_keys(_, _, _, _), do: {:error, :catalog_unavailable}
  end

  defmodule FailedRecoveryCatalogClient do
    defdelegate get_object(backend, key), to: TestCatalogClient
    defdelegate list_keys(backend, prefix, key, limit), to: TestCatalogClient
    defdelegate list_objects(backend), to: TestCatalogClient
    defdelegate delete_object(backend, key), to: TestCatalogClient

    def put_object(backend, key, bytes, content_type) do
      manifest = JSON.decode!(bytes)

      if manifest["status"] == "deleted" and
           manifest["metadata"]["simulate_recovery_failure"] == true do
        {:error, :injected_recovery_failure}
      else
        TestCatalogClient.put_object(backend, key, bytes, content_type)
      end
    end
  end

  test "scheduled cleanup can be disabled without starting a worker" do
    previous = Application.fetch_env(:gsmlg_storage, :cleanup_enabled)
    Application.put_env(:gsmlg_storage, :cleanup_enabled, false)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:gsmlg_storage, :cleanup_enabled, value)
        :error -> Application.delete_env(:gsmlg_storage, :cleanup_enabled)
      end
    end)

    assert :ignore = CleanupWorker.start_link()
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    :ok = Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})
    TestCatalogClient.setup!()
    keys = [:s3_endpoint, :s3_bucket, :cleanup_test_pid, :variant_definitions]
    previous = Map.new(keys, &{&1, Application.fetch_env(:gsmlg_storage, &1)})
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, {_, port}} = :inet.sockname(socket)
    :gen_tcp.close(socket)
    start_supervised!({Gaoxy.HTTP, plug: {PayloadStub, []}, port: port})
    Application.put_env(:gsmlg_storage, :s3_endpoint, "http://127.0.0.1:#{port}")
    Application.put_env(:gsmlg_storage, :s3_bucket, "cleanup-test")
    Application.put_env(:gsmlg_storage, :cleanup_test_pid, self())

    Application.put_env(:gsmlg_storage, :variant_definitions, %{
      "attachment" => %{"thumb" => [width: 16]}
    })

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:gsmlg_storage, key, value)
        {key, :error} -> Application.delete_env(:gsmlg_storage, key)
      end)
    end)

    %{state: %{interval: :timer.hours(1), cursor: nil}}
  end

  test "global cleanup preserves active objects with expired upload metadata" do
    file =
      manifest(1, %{
        metadata: %{"upload_expires_at" => "2020-01-01T00:00:00Z"}
      })

    assert :ok = CleanupWorker.run_cleanup()
    assert ^file = Storage.get(file.id)
  end

  test "ticks rotate past a full batch of failed processing-intent recoveries", %{
    state: state
  } do
    for n <- 1..100 do
      manifest(n, %{
        status: "processing",
        metadata: %{
          "upload_expires_at" => "2020-01-01T00:00:00Z",
          "simulate_recovery_failure" => true
        }
      })
    end

    expired =
      manifest(101, %{
        status: "processing",
        metadata: %{"upload_expires_at" => "2020-01-01T00:00:00Z"}
      })

    Application.put_env(:gsmlg_storage, :catalog_s3_client, FailedRecoveryCatalogClient)

    assert {:noreply, state} = CleanupWorker.handle_info(:cleanup, state)
    assert elem(state.cursor, 1) == key(100)
    assert %StorageFile{status: "processing"} = Storage.get(expired.id)

    assert {:noreply, state} = CleanupWorker.handle_info(:cleanup, state)
    assert state.cursor == nil
    assert %StorageFile{status: "deleted"} = Storage.get(expired.id)
    assert TestCatalogClient.count(status: "processing") == 100
  end

  test "variant retries rotate after fifty attempts even when no variants are produced", %{
    state: state
  } do
    for n <- 1..51, do: manifest(n, %{content_type: "image/png"})
    assert {:noreply, state} = CleanupWorker.handle_info(:cleanup, state)
    assert elem(state.cursor, 1) == key(50)
    finish_variant_tasks()

    reads =
      for _ <- 1..50 do
        assert_receive {:variant_read, path}, 2_000
        path
      end

    refute "/cleanup-test/payload/51" in reads
    assert TestCatalogClient.count(status: "active") == 51

    assert {:noreply, state} = CleanupWorker.handle_info(:cleanup, state)
    assert state.cursor == nil
    finish_variant_tasks()

    assert_receive {:variant_read, "/cleanup-test/payload/51"}, 2_000
    refute_receive {:variant_read, _}
  end

  test "catalog failure preserves cursor progress and the public error result", %{state: state} do
    state = %{state | cursor: {GSMLG.Storage.S3Client.current_backend_id(), key(25)}}
    Application.put_env(:gsmlg_storage, :catalog_s3_client, FailedCatalogClient)
    assert {:noreply, ^state} = CleanupWorker.handle_info(:cleanup, state)
    assert {:error, :catalog_unavailable} = CleanupWorker.run_cleanup()
  end

  test "manual cleanup keeps its public success result" do
    assert :ok = CleanupWorker.run_cleanup()
  end

  test "a million keys cost four pages and at most 200 manifest reads per tick" do
    Application.put_env(:gsmlg_storage, :catalog_s3_client, GeneratedCatalog)
    assert {:ok, cursor} = CleanupWorker.run_batch(nil)
    assert elem(cursor, 1) == key(200)
    assert :erlang.external_size(cursor) < 256
    assert Process.get(:reads) == 200
    for n <- [1, 51, 101, 151], do: assert_received({:page, ^n})
    refute_received {:page, _}

    assert {:ok, next} = CleanupWorker.run_batch(cursor)
    assert elem(next, 1) == key(400)
    assert Process.get(:reads) == 400
    assert {:ok, nil} = CleanupWorker.run_batch({elem(cursor, 0), key(999_980)})
    assert Process.get(:reads) == 420
  end

  if System.get_env("STORAGE_CLEANUP_SCALE") == "1" do
    @tag timeout: 300_000
    test "complete a million-entry sweep without retaining the catalog" do
      Application.put_env(:gsmlg_storage, :catalog_s3_client, GeneratedCatalog)

      {nil, peak} =
        Enum.reduce(1..5_000, {nil, 0}, fn tick, {cursor, peak} ->
          assert {:ok, next} = CleanupWorker.run_batch(cursor)

          for page <- 0..3 do
            first = (tick - 1) * 200 + 50 * page + 1
            assert_received {:page, ^first}
          end

          assert Process.get(:reads) == tick * 200
          assert :erlang.external_size(next) < 256
          {:memory, bytes} = Process.info(self(), :memory)
          peak = max(peak, bytes)

          if tick in [50, 500, 5_000] do
            IO.puts("scanned=#{tick * 200} process_peak_bytes=#{peak}")
          end

          {next, peak}
        end)

      assert peak < 16 * 1_048_576
    end
  end

  test "a transient list failure keeps completed pages and a switched bucket starts over" do
    Application.put_env(:gsmlg_storage, :catalog_s3_client, GeneratedCatalog)
    Process.put({GeneratedCatalog, 51}, {:error, :unavailable})
    assert {:error, :unavailable, cursor} = CleanupWorker.run_batch(nil)
    assert elem(cursor, 1) == key(50)
    Process.delete({GeneratedCatalog, 51})
    assert {:ok, next} = CleanupWorker.run_batch(cursor)
    assert elem(next, 1) == key(250)
    Application.put_env(:gsmlg_storage, :s3_bucket, "other-bucket")
    assert {:ok, reset} = CleanupWorker.run_batch(next)
    assert elem(reset, 0) != elem(cursor, 0)
    assert elem(reset, 1) == key(200)
  end

  test "a rejected, stalled, oversized or off-prefix page never drives object reads" do
    Application.put_env(:gsmlg_storage, :catalog_s3_client, GeneratedCatalog)
    cursor = {GSMLG.Storage.S3Client.current_backend_id(), key(99)}

    for keys <- [[], [key(99)], [key(101), key(100)], ["original"], Enum.map(100..150, &key/1)] do
      Process.put({GeneratedCatalog, 100}, {:ok, keys, true})
      assert {:error, :invalid_cleanup_page, nil} = CleanupWorker.run_batch(cursor)
    end

    rejected = %ExStorageServiceSdk.Error{http_status: 400, code: "InvalidArgument"}
    Process.put({GeneratedCatalog, 100}, {:error, rejected})
    assert {:error, ^rejected, nil} = CleanupWorker.run_batch(cursor)
    refute Process.get(:reads)
    assert {:ok, _} = CleanupWorker.run_batch(nil)
  end

  test "bad manifests and permanent skips leave the budget available for retries" do
    manifest(1, %{})
    TestCatalogClient.mutate_manifest!(ordered_id(1), &Map.put(&1, "version", 999))
    manifest(2, %{status: "processing", metadata: %{"upload_expires_at" => 42}})
    for n <- 3..52, do: manifest(n, %{content_type: "image/svg+xml"})
    manifest(53, %{content_type: "image/png", size: 64 * 1024 * 1024 + 1})
    manifest(54, %{content_type: "image/png", variants: %{"other" => %{"s3_key" => "other.jpg"}}})

    for _ <- 1..2 do
      assert {:ok, nil} = CleanupWorker.run_batch(nil)
      finish_variant_tasks()
      assert_receive {:variant_read, "/cleanup-test/payload/54"}
      refute_received {:variant_read, _}
    end
  end

  test "a full batch mid-page resumes after the last attempt even when that key disappears" do
    manifest(1, %{})
    for n <- 2..51, do: manifest(n, %{content_type: "image/png"})

    file =
      manifest(52, %{
        status: "processing",
        metadata: %{"upload_expires_at" => "2020-01-01T00:00:00Z"}
      })

    assert {:ok, cursor} = CleanupWorker.run_batch(nil)
    finish_variant_tasks()
    assert elem(cursor, 1) == key(51)
    TestCatalogClient.delete_file!(Storage.get(ordered_id(51)))
    assert {:ok, nil} = CleanupWorker.run_batch(cursor)
    assert %StorageFile{status: "deleted"} = Storage.get(file.id)
  end

  test "a stale tombstone cannot purge a recently deleted file" do
    current = manifest(1, %{status: "deleted"})
    cutoff = DateTime.add(DateTime.utc_now(), -3600)

    assert {:ok, ^current} =
             Storage.purge_before(%{current | updated_at: ~U[2020-01-01 00:00:00Z]}, cutoff)

    assert ^current = Storage.get(current.id)
  end

  defp manifest(n, attrs) do
    defaults = %{
      tenant: "test",
      type: "attachment",
      filename: "#{n}.txt",
      s3_key: "payload/#{n}",
      content_type: "text/plain",
      size: 1,
      status: "active",
      metadata: %{}
    }

    %StorageFile{id: ordered_id(n)}
    |> StorageFile.changeset(Map.merge(defaults, attrs))
    |> TestCatalogClient.insert_file!()
  end

  defp key(n), do: ".gsmlg-storage/objects/" <> ordered_id(n) <> ".json"

  defp ordered_id(n), do: "00000000-0000-4000-8000-" <> String.pad_leading(to_string(n), 12, "0")

  defp finish_variant_tasks do
    tasks = Task.Supervisor.children(GSMLG.TaskSupervisor)
    refs = Enum.map(tasks, &Process.monitor/1)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _pid, _reason}, 5_000)
  end
end
