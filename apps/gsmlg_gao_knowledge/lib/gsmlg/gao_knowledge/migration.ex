defmodule GSMLG.GaoKnowledge.Migration do
  @moduledoc """
  Offline GaoNote migration. The legacy database fence is durable. The operator
  must also restrict network access to source and destination storage throughout
  freeze, copying, verification, and cutover.
  """

  alias GSMLG.GaoKnowledge.Migration.{Journal, Plan, Source, Target}
  alias GSMLG.GaoNote.LegacyAccess

  @doc "Reports the durable legacy writer state."
  defdelegate legacy_mode(), to: LegacyAccess, as: :mode

  @doc "The migrated bundle, once legacy compatibility reads may use it."
  def active_bundle do
    case Journal.control() do
      %{mode: "cutover", bundle_id: bundle} -> bundle
      _other -> nil
    end
  end

  @doc "Returns durable migration progress without source content or storage credentials."
  def status do
    control = Journal.control()
    {phase, counts} = Journal.progress(control.run_id, control.mode)

    %{
      legacy_mode: legacy_mode(),
      active_bundle: if(control.mode == "cutover", do: control.bundle_id),
      target_bundle: control.bundle_id,
      phase: phase,
      counts: counts
    }
  end

  @doc "Builds a read-only inventory with diagnostics and exact target paths."
  def plan(bundle_id, opts \\ []) do
    source = Keyword.get(opts, :source, Source)
    target = Keyword.get(opts, :target, Target)
    paths = Keyword.get(opts, :paths, %{})

    with {:ok, snapshot} <- source.snapshot(opts),
         {:ok, plan} <- Plan.build(snapshot, paths) do
      diagnostics =
        case target.capture(bundle_id, opts) do
          {:ok, context} -> target_diagnostics(plan, target, context)
          {:error, reason} -> [%{severity: :error, code: "target_unavailable", reason: reason}]
        end

      {:ok,
       %{
         plan
         | diagnostics: plan.diagnostics ++ diagnostics,
           items: Enum.map(plan.items, &Map.drop(&1, [:bytes, :original]))
       }}
    end
  end

  @doc "Fences legacy SQL writers, inventories frozen data, and saves the copy plan."
  def freeze(bundle_id, opts \\ []) do
    source = Keyword.get(opts, :source, Source)
    target = Keyword.get(opts, :target, Target)
    paths = Keyword.get(opts, :paths, %{})

    with :ok <- storage_protection(opts),
         {:ok, context} <- target.capture(bundle_id, opts),
         {:ok, control} <- freeze_legacy(bundle_id),
         {:ok, snapshot} <- source.snapshot(opts),
         {:ok, plan} <- Plan.build(snapshot, paths),
         :ok <- valid_plan(plan.diagnostics),
         :ok <- available_targets(control, plan, target, context),
         {:ok, run} <- Journal.attach_run(bundle_id, run_attrs(plan, context, paths), plan.items),
         :ok <- matching_run(run, plan, context, paths) do
      {:ok, run}
    end
  end

  defp freeze_legacy(bundle_id) do
    with {:ok, control} <- Journal.frozen(bundle_id) do
      LegacyAccess.notify_sync_disabled()
      {:ok, control}
    end
  end

  @doc "Copies items with durable create-only intents and verifies resumed targets."
  def copy(run_id, opts \\ []) do
    with {:ok, run, source, snapshot, target, context, plan} <- resume(run_id, opts),
         %{mode: "frozen"} <- Journal.control(),
         :ok <- each_item(plan.items, &copy_item(&1, run, source, snapshot, target, context)),
         :ok <- source_unchanged(run, source, opts) do
      {:ok, %{run_id: run.id, copied: Enum.count(plan.items, &(&1.state == "pending"))}}
    else
      %{mode: "cutover"} -> {:error, :legacy_migration_already_cutover}
      {:error, _} = error -> error
    end
  end

  @doc "Verifies frozen source and all exact target revisions and byte digests."
  def verify(run_id, opts \\ []) do
    with {:ok, run, source, _snapshot, target, context, plan} <- resume(run_id, opts),
         :ok <- each_item(plan.items, &verify_item(&1, run, target, context)),
         :ok <- target.validate_namespace(context),
         :ok <- source_unchanged(run, source, opts),
         {:ok, verified} <- Journal.set_run_state(run, "verified") do
      {:ok, verified}
    end
  end

  @doc "Verifies the frozen migration and switches legacy compatibility reads."
  def cutover(run_id, opts \\ []) do
    case Journal.run(run_id) do
      {:ok, %{state: "cutover"} = run} ->
        {:ok, run}

      {:ok, _run} ->
        with {:ok, run} <- verify(run_id, opts), do: Journal.set_run_state(run, "cutover")

      {:error, _} = error ->
        error
    end
  end

  @doc "Reopens legacy writes only when no object creation has been attempted."
  def abort_before_copy(bundle_id), do: Journal.abort_before_copy(bundle_id)

  @doc "Replans from frozen legacy data into a different, disjoint target bundle."
  def replan(run_id, bundle_id, opts \\ []) do
    source = Keyword.get(opts, :source, Source)
    target = Keyword.get(opts, :target, Target)

    with :ok <- storage_protection(opts),
         {:ok, %{state: state} = old_run} when state in ["frozen", "verified"] <-
           Journal.run(run_id),
         {:ok, context} <- target.capture(bundle_id, opts),
         :ok <- disjoint_target(old_run.target_identity, context.identity),
         {:ok, snapshot} <- source.snapshot(opts),
         paths = Keyword.get(opts, :paths, old_run.path_map),
         {:ok, plan} <- Plan.build(snapshot, paths),
         :ok <- valid_plan(plan.diagnostics),
         :ok <- valid_plan(target_diagnostics(plan, target, context)) do
      Journal.replace_run(old_run, bundle_id, run_attrs(plan, context, paths), plan.items)
    else
      {:ok, _run} -> {:error, :legacy_migration_already_cutover}
      {:error, _} = error -> error
    end
  end

  @doc "Looks up a migrated identity once the verified run is in cutover mode."
  def lookup(bundle_id, kind, identity), do: Journal.lookup(bundle_id, kind, identity)

  defp storage_protection(opts) do
    if Keyword.get(opts, :protected_storage) == true,
      do: :ok,
      else: {:error, :storage_protection_required}
  end

  defp disjoint_target(%{"bundle" => bundle}, %{"bundle" => bundle}),
    do: {:error, :migration_target_overlap}

  defp disjoint_target(
         %{"bucket" => bucket, "prefix" => previous},
         %{"bucket" => bucket, "prefix" => replacement}
       ) do
    if String.starts_with?(previous, replacement) or String.starts_with?(replacement, previous),
      do: {:error, :migration_target_overlap},
      else: :ok
  end

  defp disjoint_target(_old, _replacement), do: :ok

  defp available_targets(%{run_id: nil}, plan, target, context),
    do: valid_plan(target_diagnostics(plan, target, context))

  defp available_targets(%{run_id: _existing}, _plan, _target, _context), do: :ok

  defp target_diagnostics(plan, target, context) do
    items =
      for item <- plan.items, is_binary(item.path), into: %{}, do: {item.path, item.identity}

    case target.preflight(context, Map.keys(items)) do
      {tag, diagnostics} when tag in [:ok, :error] and is_list(diagnostics) ->
        Enum.map(diagnostics, fn %{code: code, path: path} = detail ->
          code = if code == :already_exists, do: "target_exists", else: Atom.to_string(code)

          detail
          |> Map.merge(%{severity: :error, code: code})
          |> Map.put(:identity, Map.get(items, path))
        end)

      {:error, reason} ->
        [%{severity: :error, code: "target_unavailable", reason: reason}]
    end
  end

  defp valid_plan(diagnostics) do
    case Enum.filter(diagnostics, &(&1.severity == :error)) do
      [] -> :ok
      errors -> {:error, {:migration_plan_invalid, errors}}
    end
  end

  defp run_attrs(plan, context, paths) do
    %{
      source_checkpoint: plan.checkpoint,
      target_identity: context.identity,
      path_map: paths,
      summary: %{
        "counts" => Enum.frequencies_by(plan.items, & &1.kind),
        "history" => plan.history,
        "diagnostics" => plan.diagnostics
      }
    }
  end

  defp resume(run_id, opts) do
    source = Keyword.get(opts, :source, Source)
    target = Keyword.get(opts, :target, Target)

    with :ok <- storage_protection(opts),
         {:ok, run} <- Journal.run(run_id),
         {:ok, context} <- target.capture(run.bundle_id, opts),
         {:ok, snapshot} <- source.snapshot(opts),
         {:ok, plan} <- Plan.build(snapshot, run.path_map),
         :ok <- matching_run(run, plan, context, run.path_map),
         :ok <- valid_plan(plan.diagnostics) do
      {:ok, run, source, snapshot, target, context, plan}
    end
  end

  defp matching_run(run, plan, context, paths) do
    cond do
      run.path_map != paths -> {:error, :migration_path_map_changed}
      run.source_checkpoint != plan.checkpoint -> {:error, :source_checkpoint_changed}
      run.target_identity != context.identity -> {:error, :migration_target_changed}
      true -> :ok
    end
  end

  defp source_unchanged(run, source, opts) do
    with {:ok, snapshot} <- source.snapshot(opts),
         {:ok, plan} <- Plan.build(snapshot, run.path_map) do
      if plan.checkpoint == run.source_checkpoint,
        do: :ok,
        else: {:error, :source_checkpoint_changed}
    end
  end

  defp each_item(items, operation) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case operation.(item) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:migration_item, item.kind, item.identity, reason}}}
      end
    end)
  end

  defp copy_item(%{state: "retained"}, _run, _source, _snapshot, _target, _context), do: :ok

  defp copy_item(item, run, source, snapshot, target, context) do
    saved = Journal.item(run.id, item.kind, item.identity)

    with :ok <- verify_plan_item(item, saved) do
      case saved.state do
        "copied" -> verify_selection(saved, target, context)
        "pending" -> copy_pending(item, run, source, snapshot, target, context)
      end
    end
  end

  defp copy_pending(item, run, source, snapshot, target, context) do
    with {:ok, bytes} <- item_bytes(item, source, snapshot),
         true <- Plan.digest(bytes) == item.digest,
         {:ok, saved} <- ensure_intent(run, item, bytes, target, context) do
      case saved.state do
        "copied" -> verify_selection(saved, target, context)
        "pending" -> submit(item, saved, bytes, target, context)
      end
    else
      false -> {:error, :source_checkpoint_changed}
      {:error, _} = error -> error
    end
  end

  defp item_bytes(%{bytes: bytes}, _source, _snapshot) when is_binary(bytes), do: {:ok, bytes}
  defp item_bytes(item, source, snapshot), do: source.bytes(snapshot, item.metadata)

  defp ensure_intent(run, item, bytes, target, context) do
    Journal.item_transaction(run.id, item.kind, item.identity, fn saved ->
      if is_nil(saved.operation) do
        id = "gao-knowledge-migration:" <> Plan.fingerprint({run.id, item.kind, item.identity})

        with {:ok, operation} <- target.prepare(context, item.path, bytes, item.content_type, id) do
          Journal.update_item(saved, operation: :erlang.term_to_binary(operation))
        end
      else
        {:ok, saved}
      end
    end)
  end

  defp submit(item, saved, bytes, target, context) do
    operation = :erlang.binary_to_term(saved.operation, [:safe])

    with {:ok, %{head_revision: revision, version_id: version}} <-
           target.commit(context, operation, bytes),
         {:ok, %{"revision" => ^revision, "version" => ^version, "digest" => digest} = observed} <-
           target.read(context, item.path),
         true <- digest == item.digest,
         {:ok, _updated} <- mark_copied(saved, observed) do
      :ok
    else
      {:error, _} = error -> error
      _different -> {:error, :migration_target_revision_mismatch}
    end
  end

  defp mark_copied(saved, revision) do
    Journal.item_transaction(saved.run_id, saved.kind, saved.identity, fn current ->
      Journal.update_item(current, state: "copied", target_revision: revision)
    end)
  end

  defp verify_item(%{state: "retained"}, _run, _target, _context), do: :ok

  defp verify_item(item, run, target, context) do
    saved = Journal.item(run.id, item.kind, item.identity)
    with :ok <- verify_plan_item(item, saved), do: verify_selection(saved, target, context)
  end

  defp verify_plan_item(%{path: path, digest: digest}, %{path: path, digest: digest}), do: :ok
  defp verify_plan_item(_current, _saved), do: {:error, :migration_plan_changed}

  defp verify_selection(
         %{path: path, target_revision: revision, state: "copied"},
         target,
         context
       ) do
    case target.read(context, path) do
      {:ok, ^revision} -> :ok
      {:ok, _different} -> {:error, :migration_target_revision_mismatch}
      {:error, _} = error -> error
    end
  end

  defp verify_selection(_pending, _target, _context), do: {:error, :migration_item_not_copied}
end
