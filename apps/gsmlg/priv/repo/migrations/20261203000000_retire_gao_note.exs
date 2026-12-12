Code.require_file("../gao_note_retirement.exs", __DIR__)

defmodule GSMLG.Repo.Migrations.RetireGaoNote do
  use Ecto.Migration

  def up, do: GSMLG.Repo.GaoNoteRetirement.retire(:automatic)
  def down, do: GSMLG.Repo.GaoNoteRetirement.irreversible()
end
