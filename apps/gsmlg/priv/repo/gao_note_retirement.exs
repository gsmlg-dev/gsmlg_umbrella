defmodule GSMLG.Repo.GaoNoteRetirement do
  import Ecto.Migration, only: [execute: 1, prefix: 0, repo: 0]

  require Logger

  @retired_tables ~w(
    gao_knowledge_legacy_state gao_knowledge_migration_items gao_knowledge_migration_runs
    gao_note_sync_pins gao_note_sync_records gao_note_sync_peers
    gao_note_mcp_settings gao_note_logs gao_note_category_settings
    gao_note_labels gao_note_taggings gao_note_label_settings gao_note_tags
    gao_note_attachments gao_note_assets gao_note_references gao_notes
  )

  @storage_predicate """
  type IN ('gao_note_attachment', 'gao_note_asset')
  OR (tenant = 'gao_note' AND type IN ('asset', 'attachment'))
  """

  @retirement_flag "GSMLG_RETIRE_GAO_NOTE_DATA"

  @worker_predicate """
  worker IN (
    'GSMLG.GaoNote.Workers.IndexWorker',
    'GSMLG.GaoNote.Workers.StorageFilePurgeWorker',
    'Elixir.GSMLG.GaoNote.Workers.IndexWorker',
    'Elixir.GSMLG.GaoNote.Workers.StorageFilePurgeWorker'
  )
  """

  def retire(mode) when mode in [:automatic, :manual] do
    lock_sources!()
    opted_in? = System.get_env(@retirement_flag) == "1"

    case {mode, opted_in?, populated_sources?()} do
      {:automatic, false, true} ->
        Logger.warning(
          "Populated GaoNote sources were preserved. The required migration is applied. " <>
            "After verifying the Knowledge transfer and source archive, explicitly set " <>
            "#{@retirement_flag}=1 and apply manual Ecto migration 20261203000100 " <>
            "from gsmlg/priv/repo/manual_migrations to purge the retained sources."
        )

        :preserved

      {:manual, false, _populated} ->
        raise Ecto.MigrationError,
              "Manual GaoNote source purge requires #{@retirement_flag}=1 after transfer verification"

      _authorized ->
        purge_sources()
    end
  end

  def irreversible do
    raise Ecto.MigrationError,
          "GaoNote retirement is irreversible because deleted tables, credentials, job records and legacy catalog rows cannot be reconstructed"
  end

  defp purge_sources do
    # DROP preserves the shared tables and rejects unexpected outside foreign
    # keys. The transaction rolls back if an unreviewed dependency exists.
    for name <- @retired_tables do
      execute("DROP TABLE IF EXISTS #{qualified(name)}")
    end

    execute("DROP FUNCTION IF EXISTS #{qualified("gao_knowledge_fence_legacy_write")}()")

    for name <- ["storage_files", "storage_folders"], table_exists?(name) do
      execute("DELETE FROM #{qualified(name)} WHERE #{@storage_predicate}")
    end

    if table_exists?("styx_jobs") do
      execute("DELETE FROM #{qualified("styx_jobs")} WHERE #{@worker_predicate}")
    end
  end

  defp lock_sources! do
    # Use the prior import fence's source-table order, then lock its control row
    # table. The check and deletion share this transaction with concurrent writers.
    tables =
      ~w(gao_note_attachments gao_note_category_settings gao_note_label_settings gao_note_labels
         gao_note_logs gao_note_sync_peers gao_note_sync_pins gao_note_sync_records gao_notes) ++
        @retired_tables ++ ["storage_files", "storage_folders", "styx_jobs"]

    existing = tables |> Enum.uniq() |> Enum.filter(&table_exists?/1)

    if existing != [] do
      names = Enum.map_join(existing, ", ", &qualified/1)
      repo().query!("LOCK TABLE #{names} IN SHARE ROW EXCLUSIVE MODE")
    end
  end

  defp populated_sources? do
    Enum.any?(@retired_tables -- ["gao_knowledge_legacy_state"], &populated?(&1, "TRUE")) or
      populated?(
        "gao_knowledge_legacy_state",
        "mode <> 'legacy' OR bundle_id IS NOT NULL OR run_id IS NOT NULL"
      ) or
      Enum.any?(["storage_files", "storage_folders"], &populated?(&1, @storage_predicate)) or
      populated?("styx_jobs", @worker_predicate)
  end

  defp populated?(name, predicate) do
    if table_exists?(name) do
      %{rows: [[exists?]]} =
        repo().query!("SELECT EXISTS (SELECT 1 FROM #{qualified(name)} WHERE #{predicate})")

      exists?
    else
      false
    end
  end

  defp table_exists?(name) do
    %{rows: [[exists?]]} =
      repo().query!(
        "SELECT EXISTS (SELECT 1 FROM pg_tables WHERE schemaname = $1 AND tablename = $2)",
        [prefix() || "public", name]
      )

    exists?
  end

  defp qualified(name) do
    schema = String.replace(prefix() || "public", "\"", "\"\"")
    "\"#{schema}\".\"#{name}\""
  end
end
