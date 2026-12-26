defmodule GSMLG.Repo.Migrations.AddGaoKnowledgeScanSignature do
  use Ecto.Migration

  def change do
    alter table(:gao_knowledge_scans) do
      add :scan_signature, :text
    end
  end
end
