defmodule GSMLG.Storage.BackupStoreTest do
  use ExUnit.Case, async: true

  alias GSMLG.Storage.{BackupStore, S3Client}

  defmodule Transport do
    @behaviour ExStorageServiceSdk.Transport

    alias ExStorageServiceSdk.Error
    alias ExStorageServiceSdk.S3.Response

    @impl true
    def request(_url, request, opts) do
      [{method, reply} | rest] = Process.get(__MODULE__)
      ^method = request.method
      Process.put(__MODULE__, rest)
      send(self(), {:request, method, opts[:max_attempts], opts[:timeout]})

      if method == "PUT" do
        true =
          Enum.any?(request.headers, fn {name, value} ->
            String.downcase(name) == "if-none-match" and value == "*"
          end)
      end

      case reply do
        :lost_ack -> {:error, Error.new(:transport, "redacted", code: :closed)}
        status when is_integer(status) -> {:ok, %Response{status: status, body: ""}}
        bytes -> {:ok, %Response{status: 200, body: bytes}}
      end
    end

    @impl true
    def consume(%{body: :partial}, acc, reducer, _) do
      {:ok, _partial} = reducer.("discard me", acc)
      {:error, Error.new(:transport, "private response", code: :closed)}
    end

    def consume(%{body: bytes}, acc, reducer, _) do
      with {:ok, next} <- reducer.(bytes, acc), do: {:ok, next, %{}}
    end

    @impl true
    def close(_), do: :ok
  end

  setup do
    {:ok, client} =
      S3Client.new(
        endpoint: "http://127.0.0.1:1",
        unsigned: true,
        timeout: 5000,
        transport: Transport
      )

    %{store: %{client: client, bucket: "example", prefix: "sensitive"}}
  end

  test "a closed body is discarded and retried within one read budget", %{store: store} do
    event = [:gsmlg, :gao_knowledge, :backup_request_error]
    id = make_ref()
    :ok = :telemetry.attach(id, event, &__MODULE__.capture/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    Process.put(Transport, [{"GET", :partial}, {"GET", "correct"}])
    assert {:ok, "correct"} = BackupStore.get(store, :block, BackupStore.digest("correct"))
    assert_received {:request, "GET", 1, first}
    assert_received {:request, "GET", 1, second}
    assert second <= first and first <= 5000
    assert_received {:failure, %{attempt: 1}, metadata}

    assert metadata == %{
             operation: :get,
             kind: :block,
             category: :transport,
             code: :closed,
             status: nil
           }

    assert Process.get(Transport) == []
  end

  def capture(_event, measurements, metadata, owner) when owner == self(),
    do: send(owner, {:failure, measurements, metadata})

  def capture(_, _, _, _), do: :ok

  test "an ambiguous conditional write is confirmed by matching readback without a second PUT", %{
    store: store
  } do
    Process.put(Transport, [{"GET", 404}, {"PUT", :lost_ack}, {"GET", "original"}])
    id = BackupStore.digest("original")
    assert {:ok, ^id} = BackupStore.put_block(store, "original")
    assert Process.get(Transport) == []
  end

  test "a missing or damaged object cannot confirm a lost write", %{store: store} do
    for {response, reason} <- [{404, :backup_unavailable}, {"different", :checksum_mismatch}] do
      Process.put(Transport, [{"GET", 404}, {"PUT", :lost_ack}, {"GET", response}])
      assert {:error, ^reason} = BackupStore.put_manifest(store, "original")
      assert Process.get(Transport) == []
    end
  end

  test "a concurrent creator must have stored the expected bytes", %{store: store} do
    for {response, expected} <- [
          {"original", {:ok, BackupStore.digest("original")}},
          {"mismatch", {:error, :checksum_mismatch}}
        ] do
      Process.put(Transport, [{"GET", 404}, {"PUT", 412}, {"GET", response}])
      assert BackupStore.put_block(store, "original") == expected
      assert Process.get(Transport) == []
    end
  end

  test "corruption and access denial are terminal", %{store: store} do
    for {reply, reason} <- [{"invalid", :checksum_mismatch}, {403, {:backup_s3, 403}}] do
      Process.put(Transport, [{"GET", reply}])
      assert {:error, ^reason} = BackupStore.get(store, :block, BackupStore.digest("expected"))
      assert Process.get(Transport) == []
    end
  end
end
