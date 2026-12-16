defmodule GSMLG.GaoKnowledge.Backup.Blocks do
  @moduledoc false

  alias GSMLG.Storage.{BackupStore, EmbeddedESS}

  @size BackupStore.block_size()

  def export(backend, head, store) do
    init = %{hash: :crypto.hash_init(:sha256), size: 0, buffer: [], used: 0, blocks: []}

    with {:ok, source} <- EmbeddedESS.open_source(backend, head),
         {:ok, state} <- EmbeddedESS.reduce_source(source, init, &consume(store, &1, &2)),
         :ok <- check(state.hash, state.size, head.digest, head.size),
         {:ok, state} <- flush(store, state) do
      {:ok, Enum.reverse(state.blocks)}
    else
      {:error, reason, _state} -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  defp consume(store, data, state) do
    next = %{
      state
      | hash: :crypto.hash_update(state.hash, data),
        size: state.size + byte_size(data)
    }

    case buffer(store, data, next) do
      {:ok, state} -> {:cont, state}
      {:error, reason} -> {:halt, reason, state}
    end
  end

  defp buffer(_store, data, state) when byte_size(data) + state.used < @size,
    do: {:ok, %{state | buffer: [data | state.buffer], used: state.used + byte_size(data)}}

  defp buffer(store, data, state) do
    available = @size - state.used
    <<chunk::binary-size(available), rest::binary>> = data

    with {:ok, next} <- flush(store, %{state | buffer: [chunk | state.buffer], used: @size}) do
      buffer(store, rest, next)
    end
  end

  defp flush(_, %{used: 0} = state), do: {:ok, state}

  defp flush(store, state) do
    bytes = state.buffer |> Enum.reverse() |> IO.iodata_to_binary()

    with {:ok, digest} <- BackupStore.put_block(store, bytes) do
      {:ok, %{state | buffer: [], used: 0, blocks: [digest | state.blocks]}}
    end
  end

  def verify(store, file), do: consume_reader(reader(store, file))

  defp consume_reader(state) do
    case read(state) do
      {:more, _, next} -> consume_reader(next)
      {:done, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def reader(store, file),
    do: %{
      store: store,
      file: file,
      hash: :crypto.hash_init(:sha256),
      blocks: file["blocks"],
      size: 0
    }

  # LocalCAS only publishes a staged object after the final :done. Verify
  # the entire sequence here even after the preflight GETs have succeeded.
  def read(%{blocks: []} = state) do
    with :ok <- check(state.hash, state.size, state.file["sha256"], state.file["size"]) do
      {:done, state}
    end
  end

  def read(%{blocks: [id | rest]} = state) do
    with {:ok, bytes} <- BackupStore.get(state.store, :block, id),
         true <- byte_size(bytes) == min(@size, state.file["size"] - state.size) do
      {:more, bytes,
       %{
         state
         | blocks: rest,
           size: state.size + byte_size(bytes),
           hash: :crypto.hash_update(state.hash, bytes)
       }}
    else
      false -> {:error, :checksum_mismatch}
      {:error, _} = error -> error
    end
  end

  def verify_local(backend, head) do
    reducer = fn data, {sha, size} ->
      {:cont, {:crypto.hash_update(sha, data), size + byte_size(data)}}
    end

    with {:ok, source} <- EmbeddedESS.open_source(backend, head),
         {:ok, {sha, size}} <-
           EmbeddedESS.reduce_source(source, {:crypto.hash_init(:sha256), 0}, reducer) do
      check(sha, size, head.digest, head.size)
    else
      {:error, reason, _state} -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  defp check(hash, size, digest, size) do
    if Base.encode16(:crypto.hash_final(hash), case: :lower) == digest,
      do: :ok,
      else: {:error, :checksum_mismatch}
  end

  defp check(_, _, _, _), do: {:error, :checksum_mismatch}
end
