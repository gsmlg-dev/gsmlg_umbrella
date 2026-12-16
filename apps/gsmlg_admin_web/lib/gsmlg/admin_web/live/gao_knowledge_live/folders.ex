defmodule GSMLG.AdminWeb.GaoKnowledgeLive.Folders do
  @moduledoc false
  use GSMLG.AdminWeb, :html

  import Phoenix.LiveView, only: [put_flash: 3, start_async: 3]

  alias GSMLG.AdminWeb.GaoKnowledgeLive.Finder
  alias GSMLG.GaoKnowledge.{Bundle, FileActions, Files}

  embed_templates("folder_row.html")
  embed_templates("folder_dialog.html")

  def handle(
        "action",
        %{"path" => path, "action" => action},
        page,
        %{assigns: %{folder_action: nil}} = socket
      )
      when is_binary(path) and action in ["create", "rename", "move", "delete"] do
    if allowed?(path, action, page, socket.assigns) do
      assign(socket, :folder_action, %{
        path: path,
        action: action,
        snapshot: page.snapshot,
        destination: if(action == "rename", do: Path.basename(path), else: ""),
        error: nil
      })
    else
      socket
    end
  end

  def handle("cancel", _, _, socket), do: assign(socket, :folder_action, nil)

  def handle("apply", params, page, %{assigns: %{folder_action: %{} = folder}} = socket) do
    id = socket.assigns.bundle
    value = if folder.action == "delete", do: "", else: params["destination"]

    if is_binary(value) and page.snapshot == folder.snapshot and
         allowed?(folder.path, folder.action, page, socket.assigns) do
      destination = if folder.action == "move", do: String.trim(value, "/"), else: value
      folder = %{folder | destination: destination, error: nil}

      socket
      |> assign(folder_action: folder, file_busy?: true)
      |> start_async(:folder_action, fn -> run(id, folder) end)
    else
      socket
    end
  end

  def handle(_, _, _, socket), do: socket

  defp allowed?("", action, _, _), do: action == "create"

  defp allowed?(path, _, page, assigns) do
    path in page.directories or
      (inside?(assigns.directory, path) and has_children?({:ok, page}, assigns.listing))
  end

  # A directory supplied in the URL can actually name a file. Check that this
  # snapshot proves it has descendants before allowing changes to the trail.
  def has_children?({:ok, %{total_entries: count}}, _) when count > 0, do: true

  def has_children?({:ok, %{snapshot: snapshot}}, {:ok, %{snapshot: snapshot, files: [_ | _]}}),
    do: true

  def has_children?(_, _), do: false

  defp run(id, %{action: "create", path: parent, snapshot: snapshot, destination: name}) do
    if String.contains?(name, "/") or String.trim(name) == "" do
      {:error, :invalid_path}
    else
      Files.create_directory(id, snapshot, join(parent, name))
    end
  end

  defp run(id, folder) do
    operation =
      case folder.action do
        "delete" -> :delete
        "rename" -> {:rename, folder.destination}
        "move" -> {:move, folder.destination}
      end

    FileActions.run(id, folder.snapshot, [folder.path], operation)
  end

  def finish(%{assigns: %{folder_action: nil}} = socket, _), do: {:refresh, socket}

  def finish(socket, {:ok, {:error, :invalid_path}}) do
    invalid(socket, gettext("Enter a valid name or a directory outside the selection."))
  end

  def finish(socket, {:ok, {:error, {:filesystem_namespace_conflicts, _}}}),
    do:
      invalid(socket, gettext("The name conflicts with a file or directory, or is not portable."))

  def finish(socket, {:ok, {:error, reason}})
      when reason in [:destination_exists, :revision_conflict],
      do: invalid(socket, gettext("A file or directory already exists at this path."))

  def finish(socket, {:ok, {:ok, %{failed: []}}} = result) do
    folder = socket.assigns.folder_action
    socket = socket |> assign(:folder_action, nil) |> Finder.finish(result)

    case new_location(folder, socket.assigns) do
      nil -> {:refresh, socket}
      location -> {:navigate, location, socket}
    end
  end

  def finish(%{assigns: %{folder_action: %{action: "create"} = folder}} = socket, {:ok, {:ok, _}}) do
    socket =
      socket |> assign(:folder_action, nil) |> put_flash(:info, gettext("Directory created."))

    {:navigate, %{directory: join(folder.path, folder.destination)}, socket}
  end

  def finish(socket, result) do
    {:refresh, socket |> assign(:folder_action, nil) |> Finder.finish(result)}
  end

  defp invalid(socket, message),
    do: {:stay, update(socket, :folder_action, &%{&1 | error: message})}

  defp new_location(%{path: path, action: action, destination: destination}, assigns) do
    if inside?(assigns.directory, path) do
      case action do
        "delete" -> %{directory: parent(path)}
        "rename" -> replace_prefix(assigns, path, join(parent(path), destination))
        "move" -> replace_prefix(assigns, path, join(destination, Path.basename(path)))
      end
    end
  end

  defp replace_prefix(%{path: nil, directory: dir}, from, to),
    do: %{directory: String.replace_prefix(dir, from, to)}

  defp replace_prefix(%{path: file}, from, to), do: %{path: String.replace_prefix(file, from, to)}

  defp inside?(directory, path),
    do: directory == path or String.starts_with?(directory, path <> "/")

  defp join("", name), do: name
  defp join(parent, name), do: parent <> "/" <> name
  defp parent(path), do: if(Path.dirname(path) == ".", do: "", else: Path.dirname(path))

  defp folder_menu_id(path), do: "knowledge-folder-" <> Bundle.identity(path)
  defp folder_actions(_, false), do: []
  defp folder_actions("", true), do: ["create"]
  defp folder_actions(_, true), do: ~w(create rename move)

  defp folder_label("create"), do: gettext("New subdirectory")
  defp folder_label("rename"), do: gettext("Rename")
  defp folder_label("move"), do: gettext("Move directory")
  defp folder_label("delete"), do: gettext("Delete directory")
  defp folder_input_label("create"), do: gettext("Directory name")
  defp folder_input_label("rename"), do: gettext("New name")
  defp folder_input_label("move"), do: gettext("Destination folder from root")
  defp folder_submit_label("create"), do: gettext("Create directory")
  defp folder_submit_label(action), do: folder_label(action)
end
