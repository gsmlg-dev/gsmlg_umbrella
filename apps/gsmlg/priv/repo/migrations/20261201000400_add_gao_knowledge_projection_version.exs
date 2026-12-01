defmodule GSMLG.Repo.Migrations.AddGaoKnowledgeProjectionVersion do
  use Ecto.Migration

  def change do
    alter table(:gao_knowledge_files) do
      add :projection_version, :integer, null: false, default: 0
    end
  end
end
