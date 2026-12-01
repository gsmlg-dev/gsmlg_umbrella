defmodule GSMLG.Repo.Migrations.AddGaoKnowledgeMigration do
  use Ecto.Migration

  @legacy_tables ~w(
    gao_note_attachments gao_note_category_settings gao_note_label_settings gao_note_labels
    gao_note_logs gao_note_sync_peers gao_note_sync_pins gao_note_sync_records gao_notes
  )

  def up do
    create table(:gao_knowledge_migration_runs, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :bundle_id, :text, null: false
      add :source_checkpoint, :text, null: false
      add :target_identity, :map, null: false
      add :path_map, :map, null: false
      add :summary, :map, null: false
      add :state, :text, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create table(:gao_knowledge_migration_items, primary_key: false) do
      add :run_id, references(:gao_knowledge_migration_runs, type: :uuid, on_delete: :restrict),
        primary_key: true

      add :kind, :text, primary_key: true
      add :identity, :text, primary_key: true
      add :path, :text
      add :digest, :text
      add :original, :binary
      add :metadata, :map, null: false
      add :state, :text, null: false
      add :operation, :binary
      add :target_revision, :map
      timestamps(type: :utc_datetime_usec)
    end

    create table(:gao_knowledge_legacy_state, primary_key: false) do
      add :id, :integer, primary_key: true
      add :mode, :text, null: false
      add :bundle_id, :text
      add :run_id, references(:gao_knowledge_migration_runs, type: :uuid, on_delete: :restrict)
    end

    create constraint(:gao_knowledge_legacy_state, :gao_knowledge_legacy_singleton,
             check: "id = 1 AND mode IN ('legacy', 'frozen', 'cutover')"
           )

    execute("INSERT INTO gao_knowledge_legacy_state (id, mode) VALUES (1, 'legacy')")

    execute("""
    CREATE FUNCTION gao_knowledge_fence_legacy_write() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE current_mode text;
    BEGIN
      SELECT mode INTO STRICT current_mode
      FROM gao_knowledge_legacy_state WHERE id = 1 FOR SHARE;

      IF current_mode <> 'legacy' THEN
        RAISE EXCEPTION 'GaoNote legacy writes are fenced while mode is %', current_mode
          USING ERRCODE = '55000';
      END IF;
      IF TG_OP = 'DELETE' THEN
        RETURN OLD;
      ELSIF TG_OP = 'TRUNCATE' THEN
        RETURN NULL;
      END IF;
      RETURN NEW;
    END;
    $$
    """)

    for table <- @legacy_tables do
      execute("""
      CREATE TRIGGER gao_knowledge_fence_legacy_write
      BEFORE INSERT OR UPDATE OR DELETE ON #{table}
      FOR EACH ROW EXECUTE FUNCTION gao_knowledge_fence_legacy_write()
      """)

      execute("""
      CREATE TRIGGER gao_knowledge_fence_legacy_truncate
      BEFORE TRUNCATE ON #{table}
      FOR EACH STATEMENT EXECUTE FUNCTION gao_knowledge_fence_legacy_write()
      """)
    end
  end

  def down do
    for table <- @legacy_tables do
      execute("DROP TRIGGER gao_knowledge_fence_legacy_write ON #{table}")
      execute("DROP TRIGGER gao_knowledge_fence_legacy_truncate ON #{table}")
    end

    execute("DROP FUNCTION gao_knowledge_fence_legacy_write()")
    drop table(:gao_knowledge_legacy_state)
    drop table(:gao_knowledge_migration_items)
    drop table(:gao_knowledge_migration_runs)
  end
end
