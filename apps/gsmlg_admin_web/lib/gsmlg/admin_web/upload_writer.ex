defmodule GSMLG.AdminWeb.UploadWriter do
  @moduledoc """
  Backpressured LiveView staging. Plug owns the temporary file for the
  upload channel's lifetime, including the time before form submission.
  """
  @behaviour Phoenix.LiveView.UploadWriter

  alias GSMLG.Storage.UploadSlots

  @chunk 65_536

  def writer(_name, entry, _socket), do: {__MODULE__, entry.client_size}

  @impl true
  def init(size) when is_integer(size) and size >= 0 do
    with {:ok, slot} <- UploadSlots.acquire(:ingress) do
      with {:ok, path} <- Plug.Upload.random_file("gsmlg"),
           {:ok, io} <- File.open(path, [:binary, :write, :raw]) do
        {:ok, %{io: io, path: path, remaining: size, slot: slot}}
      else
        _ ->
          UploadSlots.release(slot)
          {:error, :upload_write_failed}
      end
    end
  end

  def init(_), do: {:error, :invalid_upload_size}

  @impl true
  def meta(state), do: %{path: state.path}

  @impl true
  def write_chunk(bytes, state)
      when is_binary(bytes) and byte_size(bytes) in 1..@chunk and
             byte_size(bytes) <= state.remaining do
    case :file.write(state.io, bytes) do
      :ok -> {:ok, %{state | remaining: state.remaining - byte_size(bytes)}}
      {:error, _} -> {:error, :upload_write_failed, state}
    end
  end

  def write_chunk("", %{remaining: 0} = state), do: {:ok, state}
  def write_chunk(_, state), do: {:error, :upload_too_large, state}

  @impl true
  def close(state, reason) do
    case {:file.close(state.io), reason, state.remaining} do
      # The channel exits after consumption, releasing both the slot and Plug file.
      {:ok, :done, 0} ->
        {:ok, state}

      {result, reason, _} ->
        UploadSlots.release(state.slot)
        Plug.Upload.delete(state.path)

        if result == :ok and reason != :done,
          do: {:ok, state},
          else: {:error, :upload_write_failed}
    end
  end
end
