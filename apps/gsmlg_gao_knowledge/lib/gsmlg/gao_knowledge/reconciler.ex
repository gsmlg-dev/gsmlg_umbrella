defmodule GSMLG.GaoKnowledge.Reconciler do
  @moduledoc "Bounded reconciliation with a durable cursor and generation fence per bundle."

  use GenServer

  import Ecto.Query

  alias GSMLG.GaoKnowledge.{Bundle, ExternalIndex, Operations, Projections}
  alias GSMLG.GaoKnowledge.State.{Operation, Scan}
  alias GSMLG.Repo
  alias GSMLG.Storage.EmbeddedESS

  @timeout 120_000

  def start_link(_args), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    send(self(), :reconcile)
    {:ok, nil}
  end

  @impl true
  def handle_info(:reconcile, state) do
    busy? =
      Bundle.configured()
      |> Enum.map(&step(&1.id))
      |> Enum.any?(&(&1 == {:ok, :more}))

    delay = if busy?, do: 50, else: Map.get(Bundle.settings(), :scan_interval_ms, 30_000)
    Process.send_after(self(), :reconcile, delay)
    {:noreply, state}
  end

  def step(bundle_id, opts \\ []) do
    with {:ok, bundle} <- Bundle.capture(bundle_id) do
      :telemetry.span([:gsmlg, :gao_knowledge, :reconcile], %{bundle: bundle_id}, fn ->
        result = reconcile(bundle, opts)
        {result, %{bundle: bundle_id, outcome: elem(result, 0)}}
      end)
    end
  end

  def status(bundle_id) do
    scan = Repo.get(Scan, bundle_id)

    backlog =
      Repo.aggregate(
        from(op in Operation,
          where: op.bundle == ^bundle_id and (is_nil(op.result) or op.refresh)
        ),
        :count
      )

    %{
      phase: if(scan, do: scan.phase, else: "waiting"),
      last_completed_at: if(scan, do: scan.completed_at),
      error: if(scan, do: scan.error),
      backlog: backlog,
      semantic_backlog: ExternalIndex.backlog(bundle_id)
    }
  end

  def rebuild(bundle_id) do
    with {:ok, _bundle} <- Bundle.capture(bundle_id) do
      locked(bundle_id, fn scan ->
        {count, _} = Projections.clear(bundle_id)

        update_scan(scan, %{
          phase: "idle",
          scan_id: nil,
          scan_signature: nil,
          sync_epoch: nil,
          cursor: nil,
          completed_at: nil,
          error: nil
        })

        count
      end)
    end
  end

  defp reconcile(bundle, opts) do
    Enum.each(Operations.pending(bundle.id, 5), &Operations.process(bundle, &1))

    case locked(bundle.id, &reconcile_locked(bundle, &1, opts)) do
      {:ok, _} = result ->
        ExternalIndex.deliver_batch(bundle.id)
        result

      {:error, reason} = result ->
        # This write never advances progress or creates absence candidates.
        Repo.update_all(from(s in Scan, where: s.bundle == ^bundle.id),
          set: [error: error_code(reason)]
        )

        result
    end
  end

  defp reconcile_locked(bundle, scan, opts) do
    with {:ok, {generation, revision}} <- EmbeddedESS.listing_revision(bundle.backend) do
      identity = Bundle.identity({bundle.backend.backend_id, generation})
      if scan.identity != nil and scan.identity != identity, do: Projections.clear(bundle.id)
      signature = Bundle.identity({identity, revision, Projections.scan_profile()})
      scan = start_scan(scan, identity, signature, opts)

      with :ok <- refresh_commits(bundle, generation, identity),
           {:ok, state} <- advance(bundle, generation, scan) do
        state
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp start_scan(scan, identity, signature, opts) do
    due? =
      is_nil(scan.completed_at) or
        DateTime.diff(DateTime.utc_now(), scan.completed_at, :millisecond) >=
          Map.get(Bundle.settings(), :scan_interval_ms, 30_000)

    reset? = scan.identity != identity or is_nil(scan.sync_epoch)

    unchanged? =
      scan.scan_signature == signature and is_nil(scan.error) and not is_nil(scan.completed_at)

    cond do
      reset? or (scan.phase == "idle" and (opts[:force] == true or (due? and not unchanged?))) ->
        update_scan(scan, %{
          identity: identity,
          sync_epoch: if(reset?, do: Ecto.UUID.generate(), else: scan.sync_epoch),
          completed_at: unless(reset?, do: scan.completed_at),
          scan_id: Ecto.UUID.generate(),
          scan_signature: signature,
          phase: "listing",
          cursor: nil
        })

      # Never certify a mixed pass with the revision of the last page.
      # An earlier key may have changed behind the listing cursor.
      scan.phase != "idle" and not is_nil(scan.scan_signature) and
          scan.scan_signature != signature ->
        update_scan(scan, %{scan_signature: nil})

      true ->
        scan
    end
  end

  defp advance(_bundle, _generation, %{phase: "idle"}), do: {:ok, :idle}

  defp advance(bundle, generation, %{phase: "listing"} = scan) do
    limit = Map.get(Bundle.settings(), :scan_page_size, 100)

    mode = if is_nil(scan.completed_at), do: :bootstrap, else: :listing

    with {:ok, page} <- EmbeddedESS.list_page(bundle.backend, bundle.prefix, scan.cursor, limit),
         true <- page.bucket_generation == generation,
         :ok <- Projections.observe_keys(bundle, page.keys, generation, scan.scan_id, mode),
         {:ok, ^generation} <- EmbeddedESS.generation(bundle.backend) do
      attrs =
        if page.next_cursor,
          do: %{cursor: page.next_cursor},
          else: %{cursor: nil, phase: "absences"}

      update_scan(scan, Map.put(attrs, :error, nil))
      {:ok, :more}
    else
      {:error, _} = error -> error
      _ -> {:error, :generation_changed}
    end
  end

  defp advance(bundle, generation, %{phase: "absences"} = scan) do
    limit = Map.get(Bundle.settings(), :scan_page_size, 100)
    keys = Projections.absence_candidates(bundle.id, scan.scan_id, limit)

    with :ok <- Projections.observe_keys(bundle, keys, generation, scan.scan_id, :absence),
         {:ok, ^generation} <- EmbeddedESS.generation(bundle.backend) do
      if length(keys) < limit do
        update_scan(scan, %{phase: "idle", completed_at: DateTime.utc_now(), error: nil})
        {:ok, :idle}
      else
        {:ok, :more}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :generation_changed}
    end
  end

  defp refresh_commits(bundle, generation, identity) do
    Repo.update_all(
      from(op in Operation,
        where: op.bundle == ^bundle.id and op.refresh,
        where: fragment("?->>'source' IS DISTINCT FROM ?", op.result, ^identity)
      ),
      set: [refresh: false]
    )

    refresh =
      Repo.all(
        from(op in Operation,
          where: op.bundle == ^bundle.id and op.refresh,
          where: fragment("?->>'source' = ?", op.result, ^identity),
          order_by: [asc: op.updated_at, asc: op.id],
          limit: 10,
          select: {op.id, op.object_key}
        )
      )

    keys = refresh |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    with :ok <- Projections.observe_keys(bundle, keys, generation, nil, :commit) do
      ids = Enum.map(refresh, &elem(&1, 0))
      Repo.update_all(from(op in Operation, where: op.id in ^ids), set: [refresh: false])
      :ok
    end
  end

  defp locked(bundle, fun) do
    now = DateTime.utc_now()

    Repo.insert_all(Scan, [%{bundle: bundle, phase: "idle", inserted_at: now, updated_at: now}],
      on_conflict: :nothing,
      conflict_target: [:bundle]
    )

    Repo.transaction(
      fn ->
        scan = Repo.one!(from(s in Scan, where: s.bundle == ^bundle, lock: "FOR UPDATE"))
        fun.(scan)
      end,
      timeout: @timeout
    )
  end

  defp update_scan(scan, attrs), do: scan |> Ecto.Changeset.change(attrs) |> Repo.update!()
  defp error_code(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_code(_reason), do: "storage_error"
end
