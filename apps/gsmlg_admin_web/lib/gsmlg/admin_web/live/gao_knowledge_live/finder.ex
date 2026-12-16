defmodule GSMLG.AdminWeb.GaoKnowledgeLive.Finder do
  @moduledoc false
  use GSMLG.AdminWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3, start_async: 3]
  import GSMLG.AdminWeb.StorageLive.Helpers, only: [format_size: 1]
  alias GSMLG.GaoKnowledge.{FileActions, History}

  embed_templates("finder_controls.html")

  def reset(socket),
    do: assign(socket, selection: [], operation: nil, destination: "", history: nil)

  def handle("select", %{"path" => path}, page, socket) do
    selected = socket.assigns.selection

    if path in page.files or path in page.directories do
      next = if path in selected, do: List.delete(selected, path), else: [path | selected]
      socket |> reset() |> assign(:selection, next)
    else
      socket
    end
  end

  def handle("select_page", _, page, socket) do
    rows = page.directories ++ page.files
    selected = if length(socket.assigns.selection) == length(rows), do: [], else: rows
    socket |> reset() |> assign(:selection, selected)
  end

  def handle("cancel", _, _, socket), do: reset(socket)

  def handle("drop", %{"source" => source, "destination" => target}, page, socket) do
    %{directory: dir, selection: selection} = socket.assigns

    if (source in page.files or source in page.directories) and
         valid_drop?(target, dir, page.directories) do
      paths = if source in selection, do: selection, else: [source]
      assign(socket, selection: paths, operation: "move", destination: target, history: nil)
    else
      socket
    end
  end

  def handle("action", %{"action" => "history"}, page, %{assigns: %{selection: [path]}} = socket) do
    if path in page.files, do: show_history(socket, path), else: socket
  end

  def handle("action", %{"action" => "rename"}, _, %{assigns: %{selection: [path]}} = socket),
    do: assign(socket, operation: "rename", destination: Path.basename(path), history: nil)

  def handle("action", %{"action" => action}, _, %{assigns: %{selection: [_ | _]}} = socket)
      when action in ["move", "copy", "delete"],
      do: assign(socket, operation: action, destination: "", history: nil)

  def handle("apply", params, page, %{assigns: %{selection: [_ | _] = paths}} = socket) do
    %{bundle: id, operation: action} = socket.assigns
    target = Map.get(params, "destination", "")

    case operation(action, target) do
      nil ->
        socket

      op ->
        snapshot = page.snapshot
        run(socket, fn -> FileActions.run(id, snapshot, paths, op) end)
    end
  end

  def handle(
        "enable_history",
        _,
        _,
        %{assigns: %{history: %{snapshot: snapshot}, selection: [path]}} = socket
      ) do
    case History.enable(socket.assigns.bundle, snapshot) do
      :ok -> show_history(socket, path)
      {:error, reason} -> error(socket, reason)
    end
  end

  def handle(
        "restore",
        %{"token" => token},
        _,
        %{assigns: %{history: %{state: :enabled}, selection: [path]}} = socket
      ) do
    id = socket.assigns.bundle
    run(socket, fn -> History.restore(id, path, token) end)
  end

  def handle(_, _, _, socket), do: socket

  defp valid_drop?(path, dir, folders) when is_binary(path) do
    path in folders or path == "" or String.starts_with?(dir, path <> "/")
  end

  defp valid_drop?(_, _, _), do: false

  defp operation("delete", _), do: :delete
  defp operation("rename", target) when is_binary(target), do: {:rename, target}

  defp operation("move", target) when is_binary(target),
    do: {:move, String.trim_trailing(target, "/")}

  defp operation("copy", target) when is_binary(target),
    do: {:copy, String.trim_trailing(target, "/")}

  defp operation(_, _), do: nil

  defp show_history(socket, path) do
    case History.list(socket.assigns.bundle, path) do
      {:ok, history} -> assign(socket, operation: "history", history: history)
      {:error, reason} -> error(socket, reason)
    end
  end

  defp run(socket, fun), do: socket |> assign(:file_busy?, true) |> start_async(:file_action, fun)

  def finish(socket, {:ok, {:ok, %{changed: n, failed: []}}}),
    do: put_flash(socket, :info, gettext("Updated %{count} files.", count: n))

  def finish(socket, {:ok, {:ok, %{changed: n, failed: [first | _] = failures}}}) do
    put_flash(
      socket,
      :error,
      gettext(
        "Updated %{count} files. %{failed} failed, including %{path}. Check both locations before retrying.",
        count: n,
        failed: length(failures),
        path: first.path
      )
    )
  end

  def finish(socket, {:ok, {:ok, %{version_id: _}}}),
    do: put_flash(socket, :info, gettext("Restored as a new version."))

  def finish(socket, {:ok, {:error, reason}}), do: error(socket, reason)
  def finish(socket, _), do: error(socket, :unknown)

  defp error(socket, reason) do
    message =
      case reason do
        :directory_changed ->
          gettext("The directory changed. Refresh and review your selection.")

        :destination_exists ->
          gettext("A destination already exists or conflicts with a folder. Nothing was changed.")

        :invalid_path ->
          gettext("Enter a valid name or a folder outside the selection.")

        :revision_conflict ->
          gettext("The file changed. Review its history again.")

        _ ->
          gettext(
            "The operation could not be completed. Refresh and check the files before retrying."
          )
      end

    put_flash(socket, :error, message)
  end

  defp action_label("rename"), do: gettext("Rename")
  defp action_label("move"), do: gettext("Move")
  defp action_label("copy"), do: gettext("Copy")
  defp action_label("delete"), do: gettext("Delete")

  defp version_date(%DateTime{} = value), do: Calendar.strftime(value, "%Y-%m-%d %H:%M:%S UTC")
  defp version_date(value) when is_binary(value), do: value
  defp version_date(_), do: "—"
end
