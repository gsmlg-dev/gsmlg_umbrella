defmodule GSMLG.GaoKnowledge.Sync.Journal do
  @moduledoc """
  Immutable observations of visible files. Writers hold the bundle scan row
  lock until commit, so a later insertion cannot appear below a checkpoint.
  Readers share that lock to fence projection rebuilds and generation changes.
  """

  import Ecto.Query

  alias GSMLG.GaoKnowledge.{Bundle, Token}
  alias GSMLG.GaoKnowledge.State.{Change, Scan}
  alias GSMLG.Repo

  @lifetime 86_400

  def clear(bundle), do: Repo.delete_all(from(c in Change, where: c.bundle == ^bundle))

  # Commits and scans can see the same transition. The ESS head revision is
  # monotonic within a generation, even when a deleted file is recreated.
  def record(bundle, path, head) do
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
