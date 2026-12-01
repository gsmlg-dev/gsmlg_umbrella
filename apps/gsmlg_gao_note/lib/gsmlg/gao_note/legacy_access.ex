defmodule GSMLG.GaoNote.LegacyAccess do
  @moduledoc "Checks the durable GaoNote write and sync state."

  import Plug.Conn

  alias GSMLG.Repo

  @sync_topic "note_sync:legacy_access"

  def mode do
    case Repo.query!("SELECT mode FROM gao_knowledge_legacy_state WHERE id = 1") do
      %{rows: [["legacy"]]} -> :legacy
      %{rows: [["frozen"]]} -> :frozen
      %{rows: [["cutover"]]} -> :cutover
    end
  end

  def write_allowed do
    case mode() do
      :legacy -> :ok
      :frozen -> {:error, :legacy_migration_in_progress}
      :cutover -> {:error, :legacy_read_only}
    end
  end

  def sync_allowed do
    case mode() do
      :legacy -> :ok
      :frozen -> {:error, :legacy_migration_in_progress}
      :cutover -> {:error, :legacy_sync_incompatible}
    end
  end

  def subscribe_sync_access, do: Phoenix.PubSub.subscribe(GSMLG.PubSub, @sync_topic)

  def notify_sync_disabled do
    if Process.whereis(GSMLG.PubSub) do
      Phoenix.PubSub.broadcast(
        GSMLG.PubSub,
        @sync_topic,
        {:gao_note_sync_disabled, :legacy_migration_in_progress}
      )
    end
  end

  def tool_allowed(read_only?) do
    case {mode(), read_only?} do
      {:legacy, _} -> :ok
      {:frozen, true} -> :ok
      {:frozen, false} -> {:error, :legacy_migration_in_progress}
      {:cutover, true} -> {:error, :legacy_tool_retired}
      {:cutover, false} -> {:error, :legacy_read_only}
    end
  end

  def message(:legacy_migration_in_progress), do: "Legacy GaoNote is paused for migration."
  def message(:legacy_read_only), do: "Legacy GaoNote is read-only. Use Gao Knowledge."
  def message(:legacy_sync_incompatible), do: "GaoNote sync v1 is unavailable after migration."
  def message(:legacy_tool_retired), do: "This legacy GaoNote tool is retired. Use Gao Knowledge."

  @behaviour Plug
  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case write_allowed() do
      :ok -> conn
      {:error, code} -> write_error(conn, code)
    end
  end

  def write_error(conn, code) do
    status = if code == :legacy_migration_in_progress, do: 503, else: 409
    body = JSON.encode!(%{errors: %{code: code, detail: message(code)}})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, body)
    |> halt()
  end
end
