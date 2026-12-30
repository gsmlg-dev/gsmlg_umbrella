defmodule GSMLG.Storage.CleanupWorker do
  @moduledoc "Recovers expired processing intents, purges tombstones and retries variants."

  use GenServer
  require Logger

  alias GSMLG.Storage
  alias GSMLG.Storage.{Catalog, S3Client}

  @page_size 50
  @pages 4
  @recoveries 100
  @variants 50
  @pause 5_000

  def start_link(opts \\ []) do
    if Application.get_env(:gsmlg_storage, :cleanup_enabled, true) do
      GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    else
      :ignore
    end
  end

  @impl true
  def init(opts) do
    interval =
      opts[:interval] || Application.get_env(:gsmlg_storage, :cleanup_interval, :timer.hours(1))

    Process.send_after(self(), :cleanup, interval)
    {:ok, %{interval: interval, cursor: nil}}
  end

  @impl true
  def handle_info(:cleanup, state) do
    {cursor, delay} =
      case run_batch(state.cursor) do
        {:ok, nil} -> {nil, state.interval}
        {:ok, cursor} -> {cursor, min(@pause, state.interval)}
        {:error, _reason, cursor} -> {cursor, state.interval}
      end

    Process.send_after(self(), :cleanup, delay)
    {:noreply, %{state | cursor: cursor}}
  end

  @doc "Run one bounded batch starting at the beginning of the catalog."
  def run_cleanup do
    case run_batch(nil) do
      {:ok, _cursor} -> :ok
      {:error, reason, _cursor} -> {:error, reason}
    end
  end

  @doc "Resume a manual sweep with the returned cursor. A nil cursor marks the end."
  def run_batch(cursor) do
    case S3Client.capture_backend() do
      {:ok, backend} -> scan(backend, resume(cursor, backend.id))
      {:error, reason} -> failed(reason, cursor)
    end
  end

  defp resume({id, ".gsmlg-storage/objects/" <> _ = key}, id) when byte_size(key) <= 1_024,
    do: key

  defp resume(_, _), do: nil

  defp scan(backend, key) do
    now = DateTime.utc_now()
    retention = Application.get_env(:gsmlg_storage, :retention_window, 30 * 24 * 3600)

    batch = %{
      now: now,
      cutoff: DateTime.add(now, -retention, :second),
      key: key,
      pages: 0,
      scanned: 0,
      failed: 0,
      recoveries: 0,
      variants: []
    }

    {result, batch} = pages(backend, batch)
    Storage.regenerate_variant_batch(Enum.reverse(batch.variants))

    counts =
      batch
      |> Map.take([:pages, :scanned, :failed, :recoveries])
      |> Map.put(:variants, length(batch.variants))

    :telemetry.execute([:gsmlg, :storage, :cleanup], counts, %{})
    result
  end

  defp pages(backend, batch) do
    case Catalog.page(backend, batch.key, @page_size) do
      {:ok, keys, more} ->
        batch =
          Enum.reduce_while(keys, %{batch | pages: batch.pages + 1}, fn key, acc ->
            acc =
              visit(Catalog.fetch_key(backend, key), %{acc | key: key, scanned: acc.scanned + 1})

            if full?(acc), do: {:halt, acc}, else: {:cont, acc}
          end)

        cond do
          not more and (keys == [] or List.last(keys) == batch.key) -> {{:ok, nil}, batch}
          batch.pages == @pages or full?(batch) -> {{:ok, cursor(backend, batch.key)}, batch}
          true -> pages(backend, batch)
        end

      {:error, reason} ->
        {failed(reason, cursor(backend, batch.key)), batch}
    end
  end

  defp full?(batch), do: batch.recoveries == @recoveries or length(batch.variants) == @variants

  defp cursor(_backend, nil), do: nil
  defp cursor(backend, key), do: {backend.id, :binary.copy(key)}

  # A rejected or non-advancing marker cannot be retried indefinitely.
  # Transient failures keep the last completed page, including earlier work this tick.
  defp failed(reason, cursor) do
    Logger.warning("Storage cleanup could not list S3 manifests")

    case reason do
      :invalid_cleanup_page -> {:error, reason, nil}
      %ExStorageServiceSdk.Error{http_status: 400} -> {:error, reason, nil}
      _ -> {:error, reason, cursor}
    end
  end

  defp visit({:error, reason}, batch) when reason in [:not_found, :invalid_key], do: batch
  defp visit({:error, _}, batch), do: %{batch | failed: batch.failed + 1}

  defp visit({:ok, file}, batch) do
    cond do
      expired_processing_intent?(file, batch.now) ->
        recovered(Storage.recover_upload(file), batch)

      file.status == "deleted" and DateTime.before?(file.updated_at, batch.cutoff) ->
        recovered(Storage.purge_before(file, batch.cutoff), batch)

      Storage.missing_variants?(file) ->
        ref = %{id: :binary.copy(file.id), backend_id: file.backend_id}
        %{batch | variants: [ref | batch.variants]}

      true ->
        batch
    end
  end

  defp recovered(result, batch) do
    failures = if match?({:error, _}, result), do: batch.failed + 1, else: batch.failed
    %{batch | recoveries: batch.recoveries + 1, failed: failures}
  end

  defp expired_processing_intent?(
         %{status: "processing", metadata: %{"upload_expires_at" => expiry}},
         now
       )
       when is_binary(expiry) do
    case DateTime.from_iso8601(expiry) do
      {:ok, expires_at, _} -> not DateTime.after?(expires_at, now)
      _ -> false
    end
  end

  defp expired_processing_intent?(_file, _now), do: false
end
