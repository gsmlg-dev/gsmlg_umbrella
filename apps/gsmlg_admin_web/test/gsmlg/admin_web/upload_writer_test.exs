defmodule GSMLG.AdminWeb.UploadWriterTest do
  use ExUnit.Case, async: false
  alias GSMLG.AdminWeb.UploadWriter

  test "file slots stay held until consumption and release when their owner exits" do
    owner = self()

    task =
      Task.async(fn ->
        {:ok, state} = UploadWriter.init(1)
        {:ok, state} = UploadWriter.write_chunk("a", state)
        {:ok, state} = UploadWriter.close(state, :done)
        send(owner, {:held, state.slot})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:held, slot}, 2_000
    assert Registry.lookup(GSMLG.Storage.UploadSlots, slot) == [{task.pid, nil}]
    send(task.pid, :finish)
    assert Task.await(task) == :ok
    assert_slot_released(slot, task.pid, 100)
  end

  test "disk rejection releases the ingress slot without opening a staged file" do
    key = :upload_disk_bytes
    old = Application.fetch_env(:gsmlg_storage, key)

    on_exit(fn ->
      case old do
        :error -> Application.delete_env(:gsmlg_storage, key)
        {:ok, bytes} -> Application.put_env(:gsmlg_storage, key, bytes)
      end
    end)

    Application.put_env(:gsmlg_storage, key, 0)
    for _ <- 1..12, do: assert({:error, :upload_capacity} = UploadWriter.init(1))
    assert Registry.keys(GSMLG.Storage.UploadSlots, self()) == []
  end

  test "a channel writes chunks to disk and retains no payload in its state" do
    data = :binary.copy(<<1>>, 65_536)
    assert {:ok, state} = UploadWriter.init(65_537)
    assert {:ok, state} = UploadWriter.write_chunk(data, state)
    assert :erlang.external_size(state) < 2048
    assert {:ok, state} = UploadWriter.write_chunk("x", state)
    assert {:ok, state} = UploadWriter.close(state, :done)
    %{path: path} = UploadWriter.meta(state)
    assert File.read!(path) == data <> "x"
  end

  test "rejects an excessive chunk or declared length and removes partial files" do
    for {size, count} <- [{65_537, 65_537}, {1, 2}] do
      assert {:ok, state} = UploadWriter.init(size)

      assert {:error, :upload_too_large, ^state} =
               UploadWriter.write_chunk(:binary.copy("a", count), state)

      assert {:ok, _} = UploadWriter.close(state, {:error, :upload_too_large})
      refute File.exists?(state.path)
    end

    assert {:ok, state} = UploadWriter.init(10)
    assert {:error, :upload_write_failed} = UploadWriter.close(state, :done)
    refute File.exists?(state.path)
  end

  # Registry processes the owner's exit asynchronously after the task replies.
  defp assert_slot_released(slot, owner, retries) do
    case Registry.lookup(GSMLG.Storage.UploadSlots, slot) do
      [{^owner, nil}] when retries > 0 ->
        Process.sleep(10)
        assert_slot_released(slot, owner, retries - 1)

      entries ->
        assert entries == []
    end
  end
end
