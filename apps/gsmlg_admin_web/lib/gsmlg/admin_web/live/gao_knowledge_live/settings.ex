defmodule GSMLG.AdminWeb.GaoKnowledgeLive.Settings do
  use GSMLG.AdminWeb, :live_view

  import GSMLG.AdminWeb.StorageLive.Helpers, only: [format_size: 1]

  alias GSMLG.Accounts.User
  alias GSMLG.GaoKnowledge.{Backup, Bundle}

  embed_templates("backup_panel.html")

  @impl true
  def mount(_params, _session, %{assigns: %{current_user: %User{}}} = socket) do
    if connected?(socket), do: Backup.Job.subscribe()

    {:ok,
     assign(socket,
       page_title: gettext("Gao Knowledge settings"),
       bundles: Enum.map(Bundle.configured(), & &1.id)
     )}
  end

  def mount(_params, _session, socket), do: {:ok, redirect(socket, to: ~p"/sign_in")}

  @impl true
  def handle_params(params, _uri, socket) do
    ids = socket.assigns.bundles
    id = Map.get(params, "bundle", List.first(ids))
    bundle = if id in ids, do: id

    {:noreply,
     assign(socket,
       bundle: bundle,
       back_url: library_url(params),
       backup_target: if(bundle, do: backup_target()),
       backup_job: if(bundle, do: Backup.Job.status(bundle))
     )}
  end

  defp library_url(params) do
    location =
      for {key, value} <- params,
          key in ~w(bundle directory path view page page_size),
          is_binary(value),
          into: %{},
          do: {key, value}

    ~p"/gao_knowledge?#{location}"
  end

  defp backup_target do
    case Backup.target() do
      {:ok, store} -> {:ok, store.bucket <> "/" <> store.prefix}
      {:error, _} = error -> error
    end
  end

  @impl true
  def handle_event(
        "backup",
        %{"action" => action},
        %{assigns: %{backup_target: {:ok, _}, bundle: id}} = socket
      )
      when action in ["export", "verify"] and is_binary(id) do
    case Backup.Job.run(id, if(action == "export", do: :export, else: :verify)) do
      {:ok, job} -> {:noreply, assign(socket, backup_job: job)}
      {:error, :already_running} -> {:noreply, assign(socket, backup_job: Backup.Job.status(id))}
      _ -> {:noreply, put_flash(socket, :error, gettext("Could not start the backup operation."))}
    end
  end

  def handle_event("backup", _, socket), do: {:noreply, socket}

  @impl true
  def handle_info({:knowledge_backup, id, job}, %{assigns: %{bundle: id}} = socket),
    do: {:noreply, assign(socket, backup_job: job)}

  def handle_info({:knowledge_backup, _, _}, socket), do: {:noreply, socket}

  defp backup_message(%{state: :running, action: :verify, total: nil}),
    do: gettext("Verifying S3 backup…")

  defp backup_message(%{state: :running, action: :verify, done: n, total: total}),
    do: gettext("Verifying %{n} of %{total} files", n: n, total: total)

  defp backup_message(%{state: :running, total: nil}), do: gettext("Reading the library…")

  defp backup_message(%{state: :running, done: n, total: total}),
    do: gettext("Backing up %{n} of %{total} files", n: n, total: total)

  defp backup_message(%{state: :completed}), do: gettext("Backup completed")
  defp backup_message(%{state: :verified}), do: gettext("Verified all backup files")

  defp backup_message(%{state: :failed, error: :source_changed}),
    do: gettext("The library changed. Retry when writes have stopped.")

  defp backup_message(%{state: :failed, error: :checksum_mismatch}),
    do: gettext("The backup checksum did not match. Check the stored objects.")

  defp backup_message(%{state: :failed, error: {:backup_s3, status}}),
    do:
      gettext("S3 returned HTTP %{status}. Check the backup destination and permissions.",
        status: status
      )

  defp backup_message(%{state: :failed}),
    do: gettext("Backup operation failed. Check the source and destination before retrying.")

  defp backup_message(_),
    do:
      gettext(
        "Back up current visible files and their metadata. Avoid editing until the backup finishes."
      )
end
