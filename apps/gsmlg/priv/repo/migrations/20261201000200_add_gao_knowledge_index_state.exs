defmodule GSMLG.Repo.Migrations.AddGaoKnowledgeIndexState do
  use Ecto.Migration

  def change do
    create table(:gao_knowledge_index_states, primary_key: false) do
      add :file_id, references(:gao_knowledge_files, on_delete: :delete_all), primary_key: true
      add :external_id, :uuid, null: false
      add :desired_revision, :text, null: false
      add :indexed_revision, :text
      add :status, :text, null: false
      add :profile, :text, null: false
      add :requested_at, :utc_datetime_usec, null: false
      add :next_attempt_at, :utc_datetime_usec, null: false
      add :error, :text
    end

    create unique_index(:gao_knowledge_index_states, [:external_id])

    create index(:gao_knowledge_index_states, [:next_attempt_at],
             where: "status IN ('queued', 'accepted', 'processing')"
           )
  end
end
