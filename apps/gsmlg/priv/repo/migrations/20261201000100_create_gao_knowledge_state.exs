defmodule GSMLG.Repo.Migrations.CreateGaoKnowledgeState do
  use Ecto.Migration

  def change do
    create table(:gao_knowledge_files) do
      add :bundle, :text, null: false
      add :backend_id, :text, null: false
      add :bucket_generation, :text, null: false
      add :object_key, :binary, null: false
      add :path, :text
      add :revision, :text, null: false
      add :seen_in, :uuid
      add :size, :bigint, null: false
      add :digest, :text, null: false
      add :mime, :text
      add :kind, :text, null: false
      add :title, :text
      add :body, :text
      add :metadata, :map
      add :diagnostics, {:array, :map}, null: false, default: []
      add :deleted, :boolean, null: false, default: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:gao_knowledge_files, [:bundle, :object_key])
    create index(:gao_knowledge_files, [:bundle, :path], where: "NOT deleted")
    create index(:gao_knowledge_files, [:bundle, :seen_in, :id], where: "NOT deleted")

    create table(:gao_knowledge_links) do
      add :file_id, references(:gao_knowledge_files, on_delete: :delete_all), null: false
      add :position, :integer, null: false
      add :revision, :text, null: false
      add :target_path, :text
      add :reference, :map, null: false
    end

    create unique_index(:gao_knowledge_links, [:file_id, :position])
    create index(:gao_knowledge_links, [:target_path])

    create table(:gao_knowledge_operations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :bundle, :text, null: false
      add :actor, :text, null: false
      add :request_id, :text, null: false
      add :object_key, :binary, null: false
      add :fingerprint, :binary, null: false
      add :intent, :binary
      add :result, :map
      add :refresh, :boolean, null: false, default: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:gao_knowledge_operations, [:bundle, :actor, :request_id])
    create index(:gao_knowledge_operations, [:inserted_at], where: "result IS NULL OR refresh")

    create table(:gao_knowledge_scans, primary_key: false) do
      add :bundle, :text, primary_key: true
      add :identity, :text
      add :scan_id, :uuid
      add :cursor, :text
      add :phase, :text, null: false, default: "idle"
      add :completed_at, :utc_datetime_usec
      add :error, :text
      timestamps(type: :utc_datetime_usec)
    end
  end
end
