defmodule GSMLG.GaoKnowledge.Sync.Journal do
  @moduledoc """
  Immutable observations of visible files. Writers hold the bundle scan row
  lock until commit, so a later insertion cannot appear below a checkpoint.
  Readers share that lock to fence projection rebuilds and generation changes.
  """

  import Ecto.Query

  alias GSMLG.GaoKnowledge.{Archive, Bundle, Token}
  alias GSMLG.GaoKnowledge.State.{Change, Operation, Scan}
  alias GSMLG.Repo
  alias GSMLG.Storage.EmbeddedESS

  @lifetime 86_400

  def clear(bundle), do: Repo.delete_all(from(c in Change, where: c.bundle == ^bundle))

  def committed_head(write, receipt) do
    fields = Map.take(write, [:backend_id, :bucket, :bucket_generation, :key])
    head = Map.put(fields, :head_revision, receipt.head_revision)

    case write.kind do
      :delete ->
        head

      :publish ->
        Map.merge(head, %{
          version_id: receipt.version_id,
          digest: write.source.content_hash,
          size: write.source.size
        })
    end
  end

  # A listing can observe a new file before the absence pass reaches the
  # previous, incompatible path. Publish the confirmed removals and additions
  # in one transaction so even a one-entry change page is safe to apply.
  def record_many(bundle, observations, current_id \\ nil)
  def record_many(_bundle, [], _current_id), do: :ok

  def record_many(bundle, observations, current_id) do
    # A committed intent can be missing from the journal even when the
    # displayed path is unchanged (file -> child -> file). Drain related
    # receipts in ESS commit order before considering the latest heads.
    bundle
    |> earlier_receipts(observations, current_id)
    |> Enum.each(&record_batch(bundle, [&1], :receipt))

    record_batch(bundle, observations, if(current_id, do: :receipt, else: :scan))
  end

  defp record_batch(bundle, changes, source) do
    case additions(bundle.id, changes) do
      [] ->
        :ok

      [{_, head} | _] = incoming ->
        paths = Enum.map(incoming, &elem(&1, 0))
        rows = from(c in Change, where: c.bundle == ^bundle.id)
        live = from(c in inventory(:baseline, rows), select: c.path)

        live
        |> Repo.stream()
        |> Stream.filter(displacement_filter(paths))
        |> Enum.each(&retire(bundle, &1, head, source))
    end

    Enum.each(changes, fn {path, head} -> append(bundle.id, path, head) end)
  end

  defp displacement_filter(paths) do
    case Archive.displacement_filter(paths) do
      {:ok, filter} -> filter
      {:error, _} -> Repo.rollback(:head_changed)
    end
  end

  defp additions(bundle, changes) do
    upserts = Enum.filter(changes, fn {_, head} -> head[:version_id] != nil end)
    paths = Enum.map(upserts, &elem(&1, 0))

    previous =
      from(c in Change,
        where: c.bundle == ^bundle and c.path in ^paths,
        distinct: c.path,
        order_by: [asc: c.path, desc: c.id],
        select: {c.path, {c.head_revision, c.version_id}}
      )
      |> Repo.all()
      |> Map.new()

    Enum.filter(upserts, fn {path, head} ->
      case previous[path] do
        nil -> true
        {_, nil} = last -> newer?(last, head.head_revision)
        _ -> false
      end
    end)
  end

  defp retire(bundle, path, head, source) do
    key = bundle.prefix <> path
    generation = head.bucket_generation

    stamp =
      case EmbeddedESS.deletion_revision(bundle.backend, key, generation) do
        {:ok, stamp} when source == :receipt and is_integer(stamp) ->
          # A later delete marker can hide a restore between two receipts.
          # As in historical_absence/3, the incompatible commit proves absence
          # at its revision. Never advance this path past the receipt being replayed.
          min(stamp, head.head_revision)

        {:ok, stamp} ->
          stamp

        {:error, :head_changed} when source == :receipt ->
          historical_absence(bundle, key, head)

        {:error, reason} ->
          Repo.rollback(reason)
      end

    append(bundle.id, path, %{
      key: key,
      backend_id: bundle.backend.backend_id,
      bucket_generation: generation,
      head_revision: stamp
    })
  end

  # A newer, restored head can hide a deletion. The ESS namespace policy
  # proves the old file was absent at the incompatible commit. Use that
  # observation only when ESS also confirms the later deletion and restore.
  defp historical_absence(bundle, key, receipt) do
    generation = receipt.bucket_generation

    with {:ok, %{bucket_generation: ^generation, head_revision: restored}} <-
           EmbeddedESS.head(bundle.backend, key),
         {:ok, removed} when is_integer(removed) <-
           EmbeddedESS.deletion_revision(bundle.backend, receipt.key, generation),
         true <- receipt.head_revision < removed and removed < restored do
      receipt.head_revision
    else
      _ -> Repo.rollback(:head_changed)
    end
  end

  # Never replay a write or lock another operation row while holding the
  # scan lock. A concurrent retry can already hold that row lock.
  defp earlier_receipts(bundle, [{_, first} | _] = observations, current_id) do
    pending =
      from(op in Operation,
        where: op.bundle == ^bundle.id and is_nil(op.result) and like(op.actor, "sync:%"),
        select: {op.id, op.object_key, op.intent}
      )

    observed = Map.new(observations)
    upserts = for {path, head} <- observations, head[:version_id], do: path
    displaced? = displacement_filter(upserts)
    cutoff = if current_id, do: first.head_revision

    # The scan lock precedes all head reads. For a recovered commit only
    # consider receipts that predate it, even on another path.
    receipts =
      for {id, key, intent} <- Repo.stream(pending),
          id != current_id,
          {:ok, path} <- [Bundle.relative_path(bundle, key)],
          Map.has_key?(observed, path) or displaced?.(path),
          head = Map.get(observed, path, %{first | head_revision: cutoff}),
          prior <- recover_head(bundle.backend, head, :erlang.binary_to_term(intent, [:safe])) do
        {path, prior}
      end

    Enum.sort_by(receipts, fn {_path, head} -> head.head_revision end)
  end

  defp recover_head(backend, observed, {:sync, %{write: write}})
       when write.backend_id == observed.backend_id and
              write.bucket_generation == observed.bucket_generation do
    case EmbeddedESS.resolve_operation(backend, write.operation_id) do
      {:ok, receipt}
      when is_nil(observed.head_revision) or receipt.head_revision < observed.head_revision ->
        [committed_head(write, receipt)]

      {:ok, _} ->
        []

      {:error, :operation_pending} ->
        []

      {:error, _} ->
        Repo.rollback(:operation_pending)
    end
  end

  defp recover_head(_, _, _), do: []

  defp append(bundle, path, head) do
    previous =
      Repo.one(
        from(c in Change,
          where: c.bundle == ^bundle and c.path == ^path,
          order_by: [desc: c.id],
          limit: 1,
          select: {c.head_revision, c.version_id}
        )
      )

    if newer?(previous, head.head_revision) do
      Repo.insert!(%Change{
        bundle: bundle,
        path: path,
        operation_id: operation_id(head),
        head_revision: head.head_revision,
        version_id: head[:version_id],
        digest: head[:digest],
        size: head[:size]
      })
    end
  end

  defp newer?({_, nil}, nil), do: false
  defp newer?({last, _}, next) when is_integer(last) and is_integer(next), do: next > last
  defp newer?(_, _), do: true

  def operation_id(head) do
    Bundle.identity({head.backend_id, head.bucket_generation, head.key, head.head_revision})
  end

  def page(ctx, action, params) do
    limit = Map.get(params, "limit", 100)

    if is_integer(limit) and limit in 1..500 and map_size(Map.drop(params, ~w(limit cursor))) == 0 do
      Repo.transaction(fn ->
        scan = Repo.one(from(s in Scan, where: s.bundle == ^ctx.bundle.id, lock: "FOR SHARE"))

        with {:ok, position} <- position(ctx, action, params, scan),
             :ok <- ready(scan, ctx.source) do
          entries(ctx, action, position, limit, scan.sync_epoch)
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    else
      {:error, :invalid_input}
    end
  end

  defp ready(%{identity: source, completed_at: completed, sync_epoch: epoch}, source)
       when not is_nil(completed) and not is_nil(epoch),
       do: :ok

  defp ready(_, _), do: {:error, :sync_not_ready}

  defp position(ctx, action, %{"cursor" => cursor}, scan) do
    case Token.verify(:sync_cursor, cursor) do
      {:ok, {^action, scope, epoch, expiry, after_id, checkpoint}} ->
        cond do
          scope != ctx.scope -> {:error, :scope_changed}
          is_nil(scan) or epoch != scan.sync_epoch -> {:error, :cursor_expired}
          expiry <= System.system_time(:second) -> {:error, :cursor_expired}
          true -> {:ok, {after_id, checkpoint, expiry}}
        end

      _ ->
        {:error, :invalid_cursor}
    end
  end

  defp position(_ctx, :baseline, _, _), do: {:ok, {0, nil, nil}}
  defp position(_ctx, :changes, _, _), do: {:error, :invalid_cursor}

  defp entries(ctx, action, {after_id, bound, expiry}, limit, epoch) do
    all = from(c in Change, where: c.bundle == ^ctx.bundle.id)
    high = Repo.aggregate(all, :max, :id) || 0
    if after_id > high or (bound != nil and bound > high), do: Repo.rollback(:cursor_expired)
    checkpoint = bound || high
    rows = from(c in all, where: c.id <= ^checkpoint)

    page =
      from(c in inventory(action, rows),
        where: c.id > ^after_id,
        order_by: c.id,
        limit: ^(limit + 1)
      )
      |> Repo.all()

    {items, rest} = Enum.split(page, limit)
    done = rest == []
    now = System.system_time(:second)

    next =
      if done do
        {:changes, ctx.scope, epoch, now + @lifetime, checkpoint, nil}
      else
        {action, ctx.scope, epoch, expiry || now + @lifetime, List.last(items).id, checkpoint}
      end

    {:ok, cursor} = Token.sign(:sync_cursor, next)

    %{
      scope: ctx.scope,
      entries: Enum.map(items, &entry(ctx, &1)),
      complete: done,
      cursor: cursor
    }
  end

  defp inventory(:changes, rows), do: rows

  defp inventory(:baseline, rows) do
    # Pick the last observation *before* excluding deletions and paginating.
    latest = from(c in rows, distinct: c.path, order_by: [asc: c.path, desc: c.id])
    from(c in subquery(latest), where: not is_nil(c.version_id))
  end

  defp entry(_ctx, %{version_id: nil} = row) do
    %{"kind" => "delete", "path" => row.path, "operation_id" => row.operation_id}
  end

  defp entry(ctx, row) do
    revision = %{
      backend_id: ctx.bundle.backend.backend_id,
      bucket: ctx.bundle.bucket,
      bucket_generation: ctx.generation,
      key: ctx.bundle.prefix <> row.path,
      head_revision: row.head_revision,
      version_id: row.version_id,
      digest: row.digest
    }

    file(ctx.bundle.id, row.path, revision, row.size)
    |> Map.merge(%{"kind" => "upsert", "operation_id" => row.operation_id})
  end

  def file(bundle, path, revision, size) do
    {:ok, token} = Token.sign(:revision, {bundle, revision})
    %{"path" => path, "revision" => token, "size" => size, "sha256" => revision.digest}
  end
end
