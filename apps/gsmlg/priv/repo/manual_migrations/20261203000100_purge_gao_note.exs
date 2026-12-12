Code.require_file("../gao_note_retirement.exs", __DIR__)

defmodule GSMLG.Repo.ManualMigrations.PurgeGaoNote do
  use Ecto.Migration

  def up, do: GSMLG.Repo.GaoNoteRetirement.retire(:manual)
  def down, do: GSMLG.Repo.GaoNoteRetirement.irreversible()
end
