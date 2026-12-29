defmodule GSMLG.Storage.UploadSlots do
  @moduledoc """
  Per-node admission for upload channels, object transfers and image decoding.

  A slot belongs to its process. Registry also releases it if the owner exits
  before the normal cleanup path runs. No waiting queue holds incoming bytes.
  """

  @limits %{ingress: 10, transfer: 4, variant: 2}

  def child_spec(_opts), do: Registry.child_spec(keys: :unique, name: __MODULE__)

  def acquire(kind) do
    limit =
      Application.get_env(:gsmlg_storage, :upload_slots, %{})
      |> Map.get(kind, Map.fetch!(@limits, kind))

    if is_integer(limit) and limit > 0 do
      Enum.find_value(1..limit, {:error, :upload_busy}, fn index ->
        key = {kind, index}

        case Registry.register(__MODULE__, key, nil) do
          {:ok, _} -> {:ok, key}
          {:error, {:already_registered, _}} -> nil
        end
      end)
    else
      {:error, :upload_busy}
    end
  end

  def release(slot), do: Registry.unregister(__MODULE__, slot)

  def run(kind, fun) do
    with {:ok, slot} <- acquire(kind) do
      try do
        fun.()
      after
        release(slot)
      end
    end
  end
end
