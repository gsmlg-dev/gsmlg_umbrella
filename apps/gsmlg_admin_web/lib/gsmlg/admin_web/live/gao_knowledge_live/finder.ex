defmodule GSMLG.AdminWeb.GaoKnowledgeLive.Finder do
  @moduledoc false
  use GSMLG.AdminWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3, start_async: 3]
  import GSMLG.AdminWeb.StorageLive.Helpers, only: [format_size: 1]
  alias GSMLG.GaoKnowledge.{FileActions, History}

  embed_templates("finder_controls.html")

  def page_selected?({:ok, page}, selection),
    do: selection != [] and length(selection) == length(page.files) + length(page.directories)

  def page_selected?(_, _), do: false

  def page_checkbox(assigns) do
    assigns = Map.put(assigns, :checked, page_selected?(assigns.listing, assigns.selection))

    ~H"""
    <input
      type="checkbox"
      id="knowledge-select-page"
      class="checkbox checkbox-sm"
      aria-label={gettext("Select all files on this page")}
      title={gettext("Select all files on this page")}
      phx-click="finder_select_page"
      checked={@checked}
      aria-checked={if @selection != [] && !@checked, do: "mixed", else: to_string(@checked)}
      disabled={@busy}
    />
    """
  end

  def row_actions(assigns) do
    ~H"""
    <div class="data-grid-row-actions">
      <button
        :for={action <- ~w(rename move delete edit)}
        type="button"
        class={["btn btn-ghost btn-sm btn-square", action == "delete" && "text-error"]}
        phx-click="finder_row_action"
        phx-value-action={action}
        phx-value-path={@entry.path}
        title={action_label(action)}
        aria-label={
          gettext("%{action} %{file}", action: action_label(action), file: Path.basename(@entry.path))
        }
        disabled={@busy || (action == "edit" && !edit_candidate?(@entry))}
      >
        <.dm_mdi name={action_icon(action)} class="size-4" />
      </button>
    </div>
    """
  end

  # Only the file preview can establish whether the bytes are editable UTF-8.
  defp edit_candidate?(%{size: size}) when is_integer(size) and size > 4_194_304, do: false

  defp edit_candidate?(entry) do
    case MIME.from_path(entry.path) do
      "image/svg+xml" -> true
      "image/" <> _ -> false
      "audio/" <> _ -> false
      "video/" <> _ -> false
      type -> type not in ["application/pdf", "application/zip"]
    end
  end

  def selection_actions(assigns) do
    ~H"""
    <button
      :for={action <- ~w(rename move copy delete history)}
      id={"knowledge-" <> action}
      type="button"
      class={["btn btn-sm btn-square btn-ghost", action == "delete" && !@disabled && "text-error"]}
      phx-click="finder_action"
      phx-value-action={action}
      aria-label={action_label(action)}
      title={action_label(action)}
      disabled={@disabled || !available?(action, @selection, @listing)}
    >
      <.dm_mdi name={action_icon(action)} class="size-5" />
    </button>
    <button
      class="btn btn-sm btn-square btn-ghost"
      type="button"
      phx-click="finder_clear"
      aria-label={gettext("Clear selection")}
      title={gettext("Clear selection")}
      disabled={@disabled}
    >
      <.dm_mdi name="close" class="size-5" />
    </button>
    """
  end

  defp available?("rename", selection, _), do: length(selection) == 1

  defp available?("history", [path], {:ok, page}), do: path in page.files
  defp available?("history", _, _), do: false

  defp available?(_, _, _), do: true

  def reset(socket),
    do: assign(socket, selection: [], operation: nil, history: nil)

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
    selected = if page_selected?({:ok, page}, socket.assigns.selection), do: [], else: rows
    socket |> reset() |> assign(:selection, selected)
  end

  def handle("clear", _, _, socket), do: reset(socket)
  def handle("cancel", _, _, socket), do: assign(socket, operation: nil, history: nil)

  def handle("row_action", %{"action" => action, "path" => path}, page, socket)
      when action in ["rename", "move", "delete"] do
    if path in page.files do
      confirm(socket, action, [path])
    else
      socket
    end
  end

  def handle("drop", %{"source" => source, "destination" => target}, page, socket) do
    %{directory: dir, selection: selection} = socket.assigns

    if (source in page.files or source in page.directories) and
         valid_drop?(target, dir, page.directories) do
      paths = if source in selection, do: selection, else: [source]
      confirm(socket, "move", paths, target)
    else
      socket
    end
  end

  def handle("action", %{"action" => "history"}, page, %{assigns: %{selection: [path]}} = socket) do
    if path in page.files, do: show_history(socket, path), else: socket
  end

  def handle("action", %{"action" => "rename"}, _, %{assigns: %{selection: [path]}} = socket),
    do: confirm(socket, "rename", [path])

  def handle(
        "action",
        %{"action" => action},
        _,
        %{assigns: %{selection: [_ | _] = paths}} = socket
      )
      when action in ["move", "copy", "delete"],
      do: confirm(socket, action, paths)

  def handle(
        "apply",
        params,
        page,
        %{assigns: %{operation: %{action: action, paths: paths}}} = socket
      ) do
    id = socket.assigns.bundle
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

  # A row action has its own target. Cancel leaves the page selection untouched.
  defp confirm(socket, "rename", [path]),
    do: confirm(socket, "rename", [path], Path.basename(path))

  defp confirm(socket, action, paths), do: confirm(socket, action, paths, "")

  defp confirm(socket, action, paths, destination) do
    assign(socket,
      operation: %{action: action, paths: paths, destination: destination},
      history: nil
    )
  end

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
      {:ok, history} -> assign(socket, operation: nil, history: history)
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

  defp action_icon("rename"), do: "form-textbox"
  defp action_icon("move"), do: "file-move-outline"
  defp action_icon("copy"), do: "content-copy"
  defp action_icon("delete"), do: "delete-outline"
  defp action_icon("history"), do: "history"
  defp action_icon("edit"), do: "pencil-outline"

  defp action_label("history"), do: gettext("Version history")
  defp action_label("edit"), do: gettext("Edit")
  defp action_label("rename"), do: gettext("Rename")
  defp action_label("move"), do: gettext("Move")
  defp action_label("copy"), do: gettext("Copy")
  defp action_label("delete"), do: gettext("Delete")

  defp version_date(%DateTime{} = value), do: Calendar.strftime(value, "%Y-%m-%d %H:%M:%S UTC")
  defp version_date(value) when is_binary(value), do: value
  defp version_date(_), do: "—"
end
