defmodule GSMLG.GaoKnowledge.Migration.Journal.Run do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "gao_knowledge_migration_runs" do
    field(:bundle_id, :string)
    field(:source_checkpoint, :string)
    field(:target_identity, :map)
    field(:path_map, :map)
    field(:summary, :map)
    field(:state, :string)
    timestamps(type: :utc_datetime_usec)
  end
end

defmodule GSMLG.GaoKnowledge.Migration.Journal.Item do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "gao_knowledge_migration_items" do
    field(:run_id, :binary_id, primary_key: true)
    field(:kind, :string, primary_key: true)
    field(:identity, :string, primary_key: true)
    field(:path, :string)
    field(:digest, :string)
    field(:original, :binary)
    field(:metadata, :map)
    field(:state, :string)
    field(:operation, :binary)
    field(:target_revision, :map)
    timestamps(type: :utc_datetime_usec)
  end
end

defmodule GSMLG.GaoKnowledge.Migration.Journal do
  @moduledoc false

  import Ecto.Query

  alias GSMLG.GaoKnowledge.Bundle
  alias GSMLG.GaoKnowledge.Migration.Journal.{Item, Run}
  alias GSMLG.GaoKnowledge.State.File
  alias GSMLG.Repo

  @legacy_tables """
  gao_note_attachments, gao_note_category_settings, gao_note_label_settings, gao_note_labels,
  gao_note_logs, gao_note_sync_peers, gao_note_sync_pins, gao_note_sync_records, gao_notes
  """

  def control do
    %{rows: [[mode, bundle_id, run_id]]} =
      Repo.query!(
        "SELECT mode, bundle_id, run_id::text FROM gao_knowledge_legacy_state WHERE id = 1"
      )

    %{mode: mode, bundle_id: bundle_id, run_id: run_id}
  end

  def frozen(bundle_id) do
    Repo.transact(
      fn ->
        # A prior statement-level trigger holds FOR SHARE on the control row until the writer
        # finishes. Lock the source tables first, so in-flight writers can finish before freezing.
        Repo.query!("LOCK TABLE #{@legacy_tables} IN SHARE ROW EXCLUSIVE MODE", [],
          timeout: 60_000
        )

        case control() do
          %{mode: "legacy"} -> freeze(bundle_id)
          %{mode: "frozen", bundle_id: ^bundle_id} = control -> {:ok, control}
          _other -> {:error, :legacy_state_conflict}
        end
      end,
      timeout: 65_000
    )
  end

  defp freeze(bundle_id) do
    now = System.system_time(:millisecond)

    if Repo.exists?(
         from(record in "gao_note_sync_records",
           where: record.kind == "lease",
           where: fragment("(?->>'expires_at')::bigint > ?", record.data, ^now)
         )
       ) do
      {:error, :active_sync_leases}
    else
      Repo.query!(
        "UPDATE gao_knowledge_legacy_state SET mode = 'frozen', bundle_id = $1 WHERE id = 1",
        [bundle_id]
      )

      {:ok, %{mode: "frozen", bundle_id: bundle_id, run_id: nil}}
    end
  end

  def attach_run(bundle_id, attrs, items) do
    Repo.transact(
      fn ->
        lock_control!()

        case control() do
          %{mode: "frozen", bundle_id: ^bundle_id, run_id: nil} ->
            insert_run(bundle_id, attrs, items)

          %{mode: "frozen", bundle_id: ^bundle_id, run_id: id} ->
            {:ok, Repo.get!(Run, id)}

          _other ->
            {:error, :legacy_state_conflict}
        end
      end,
      timeout: 60_000
    )
  end

  def replace_run(%Run{id: previous}, bundle_id, attrs, items) do
    Repo.transact(
      fn ->
        lock_control!()

        case control() do
          %{mode: "frozen", run_id: ^previous} ->
            run = Repo.get!(Run, previous)
            Repo.update!(Ecto.Changeset.change(run, state: "abandoned"))

            Repo.query!("UPDATE gao_knowledge_legacy_state SET bundle_id = $1 WHERE id = 1", [
              bundle_id
            ])

            insert_run(bundle_id, attrs, items)

          _other ->
            {:error, :legacy_state_conflict}
        end
      end,
      timeout: 60_000
    )
  end

  defp insert_run(bundle_id, attrs, items) do
    run = Repo.insert!(struct!(%Run{bundle_id: bundle_id, state: "frozen"}, attrs))
    time = DateTime.utc_now()

    Enum.each(items, fn item ->
      Repo.insert!(%Item{
        run_id: run.id,
        kind: item.kind,
        identity: item.identity,
        path: item.path,
        digest: item.digest,
        original: item.original,
        metadata: item.metadata,
        state: item.state,
        inserted_at: time,
        updated_at: time
      })
    end)

    Repo.query!("UPDATE gao_knowledge_legacy_state SET run_id = $1 WHERE id = 1", [
      Ecto.UUID.dump!(run.id)
    ])

    {:ok, run}
  end

  def run(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Run{} = run <- Repo.get(Run, id),
         %{run_id: ^id, mode: mode} when mode in ["frozen", "cutover"] <- control() do
      {:ok, run}
    else
      _ -> {:error, :migration_run_not_current}
    end
  end

  def progress(nil, mode), do: {mode, %{}}

  def progress(id, _mode) do
    %{state: state} = Repo.get!(Run, id)

    counts =
      Repo.all(
        from(item in Item,
          where: item.run_id == ^id,
          group_by: item.state,
          select: {item.state, count()}
        )
      )
      |> Map.new()

    {state, counts}
  end

  def item(run_id, kind, identity),
    do: Repo.get_by!(Item, run_id: run_id, kind: kind, identity: identity)

  def item_transaction(run_id, kind, identity, operation) do
    Repo.transact(
      fn ->
        Repo.query!("SELECT id FROM gao_knowledge_legacy_state WHERE id = 1 FOR SHARE")

        case control() do
          %{mode: "frozen", run_id: ^run_id} ->
            item =
              Repo.one!(
                from(item in Item,
                  where:
                    item.run_id == ^run_id and item.kind == ^kind and item.identity == ^identity,
                  lock: "FOR UPDATE"
                )
              )

            operation.(item)

          _other ->
            {:error, :migration_run_not_current}
        end
      end,
      timeout: 120_000
    )
  end

  def abort_before_copy(bundle_id) do
    Repo.transact(fn ->
      lock_control!()

      case control() do
        %{mode: "frozen", bundle_id: ^bundle_id, run_id: run_id} -> abort_run(run_id)
        _other -> {:error, :legacy_state_conflict}
      end
    end)
  end

  defp abort_run(nil), do: reopen_legacy()

  defp abort_run(run_id) do
    if Repo.exists?(
         from(item in Item, where: item.run_id == ^run_id and not is_nil(item.operation))
       ) do
      {:error, :migration_copy_already_attempted}
    else
      run = Repo.get!(Run, run_id)
      Repo.update!(Ecto.Changeset.change(run, state: "aborted"))
      reopen_legacy()
    end
  end

  defp reopen_legacy do
    Repo.query!(
      "UPDATE gao_knowledge_legacy_state SET mode = 'legacy', bundle_id = NULL, run_id = NULL WHERE id = 1"
    )

    {:ok, :legacy}
  end

  def update_item(item, changes), do: Repo.update(Ecto.Changeset.change(item, changes))

  def set_run_state(%Run{} = run, state) do
    Repo.transact(fn ->
      lock_control!()

      case control() do
        %{mode: "frozen", run_id: id} when id == run.id ->
          transition(run, state)

        %{mode: "cutover", run_id: id} when id == run.id and state == "cutover" ->
          {:ok, Repo.get!(Run, id)}

        _other ->
          {:error, :legacy_state_conflict}
      end
    end)
  end

  defp transition(run, "cutover") do
    case Repo.get!(Run, run.id) do
      %{state: "verified"} = verified ->
        Repo.query!("UPDATE gao_knowledge_legacy_state SET mode = 'cutover' WHERE id = 1")
        Repo.update(Ecto.Changeset.change(verified, state: "cutover"))

      _unverified ->
        {:error, :migration_not_verified}
    end
  end

  defp transition(run, "verified"), do: Repo.update(Ecto.Changeset.change(run, state: "verified"))

  def lookup(bundle_id, kind, identity) do
    case control() do
      %{mode: "cutover", bundle_id: ^bundle_id, run_id: run_id} ->
        lookup_run(run_id, kind, identity)

      _other ->
        {:error, :legacy_mapping_unavailable}
    end
  end

  def projected_notes(bundle_id, paths \\ nil, term \\ "") do
    with %{mode: "cutover", bundle_id: ^bundle_id, run_id: run_id} <- control(),
         backend_id when is_binary(backend_id) <- Bundle.backend_identity(bundle_id),
         %Run{target_identity: %{"backend" => ^backend_id, "generation" => generation}}
         when is_binary(generation) <- Repo.get(Run, run_id) do
      query =
        from(item in Item,
          join: file in File,
          on: file.bundle == ^bundle_id and file.path == item.path and not file.deleted,
          where: item.run_id == ^run_id and item.kind == "note" and item.state == "copied",
          where: file.backend_id == ^backend_id and file.bucket_generation == ^generation,
          where: file.kind in ["concept", "markdown"],
          order_by: [desc: fragment("?->>'created_at'", item.metadata), asc: item.identity],
          select: {%{metadata: item.metadata}, map(file, [:path, :title, :metadata])}
        )

      query
      |> filter_paths(paths)
      |> filter_term(term)
      |> Repo.all()
    else
      _ -> []
    end
  end

  defp filter_paths(query, paths) when is_list(paths),
    do: where(query, [_item, file], file.path in ^paths)

  defp filter_paths(query, nil), do: query

  defp filter_term(query, ""), do: query

  defp filter_term(query, term) do
    escaped =
      term
      |> String.replace(<<92>>, <<92, 92>>)
      |> String.replace("%", <<92, 37>>)
      |> String.replace("_", <<92, 95>>)

    pattern = "%" <> escaped <> "%"

    where(
      query,
      [_item, file],
      ilike(file.path, ^pattern) or ilike(file.title, ^pattern) or ilike(file.body, ^pattern)
    )
  end

  def attachments(bundle_id, note_id) do
    case control() do
      %{mode: "cutover", bundle_id: ^bundle_id, run_id: run_id} ->
        from(item in Item, where: item.run_id == ^run_id and item.state == "copied")
        |> match_metadata("attachment", "note_id", note_id)
        |> order_by([item], item.path)
        |> Repo.all()
        |> Enum.map(fn item ->
          fields = item.metadata

          %{
            id: fields["api_id"],
            path: fields["original_path"],
            mime: fields["mime"],
            description: fields["description"]
          }
        end)

      _other ->
        []
    end
  end

  defp lookup_run(run_id, kind, identity) do
    query = from(item in Item, where: item.run_id == ^run_id and item.state == "copied")

    candidates =
      case {kind, identity} do
        {:note, id} ->
          from(item in query, where: item.kind == "note" and item.identity == ^id)

        {:note_api, id} ->
          match_metadata(query, "note", "api_id", id)

        {:attachment, id} ->
          from(item in query, where: item.kind == "attachment" and item.identity == ^id)

        {:attachment_api, {note_id, id}} ->
          attachment_mapping(query, note_id, "api_id", id)

        {:attachment_path, {note_id, path}} ->
          attachment_mapping(query, note_id, "original_path", ensure_dot_prefix(path))

        {:storage_file, {note_id, id}} ->
          attachment_mapping(query, note_id, "storage_file_id", id)
      end

    case candidates |> limit(2) |> Repo.all() do
      [item] ->
        target = Repo.get!(Run, run_id).target_identity
        {:ok, %{path: item.path, digest: item.digest, metadata: item.metadata, target: target}}

      [] ->
        {:error, :not_found}

      _copies ->
        {:error, :ambiguous_legacy_mapping}
    end
  end

  defp match_metadata(query, kind, field, value) do
    from(item in query,
      where: item.kind == ^kind,
      where: fragment("?->>? = ?", item.metadata, ^field, ^value)
    )
  end

  defp attachment_mapping(query, note_id, field, value) do
    query
    |> match_metadata("attachment", "note_id", note_id)
    |> match_metadata("attachment", field, value)
  end

  defp ensure_dot_prefix("./" <> _ = path), do: path
  defp ensure_dot_prefix(path), do: "./" <> path

  defp lock_control! do
    Repo.query!("SELECT id FROM gao_knowledge_legacy_state WHERE id = 1 FOR UPDATE")
  end
end
