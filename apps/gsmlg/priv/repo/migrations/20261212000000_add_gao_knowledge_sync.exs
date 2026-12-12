defmodule GSMLG.Repo.Migrations.AddGaoKnowledgeSync do
  use Ecto.Migration

  def change do
    alter table(:gao_knowledge_scans) do
      add :sync_epoch, :uuid
    end

    create table(:gao_knowledge_changes) do
      add :bundle, :text, null: false
      add :path, :text, null: false
      add :operation_id, :text, null: false
      add :head_revision, :bigint
      add :version_id, :text
      add :digest, :text
      add :size, :bigint
    end

    create index(:gao_knowledge_changes, [:bundle, :id])
    create index(:gao_knowledge_changes, [:bundle, :path, :id])
  end
end
