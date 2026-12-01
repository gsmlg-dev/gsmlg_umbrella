defmodule GSMLG.AdminWeb.GaoKnowledgeLive.Index do
  use GSMLG.AdminWeb, :live_view

  alias GSMLG.Accounts.User
  alias GSMLG.GaoKnowledge

  alias GSMLG.GaoKnowledge.{
    Bundle,
    ExternalIndex,
    Files,
    Migration,
    Projections,
    Reconciler,
    Token
  }

  alias GSMLG.GaoKnowledge.Path, as: KnowledgePath

  @impl true
  def mount(_params, _session, %{assigns: %{current_user: %User{}}} = socket) do
    {:ok,
     socket
     |> assign(page_title: gettext("Gao Knowledge"))
     |> allow_upload(:file, accept: :any, max_entries: 1, max_file_size: 33_554_432)}
  end

  def mount(_params, _session, socket), do: {:ok, redirect(socket, to: ~p"/sign_in")}

  @impl true
  def handle_params(params, _uri, socket) do
    bundles = Bundle.configured()
    bundle = select_bundle(bundles, params["bundle"])
    path = params["path"]

    directory =
      case valid_path?(path) do
        true -> parent_directory(path)
        false -> Map.get(params, "directory", "")
      end

    socket =
      socket
      |> assign(
        bundles: bundles,
        bundle: bundle,
        unknown_bundle?: not is_nil(params["bundle"]) and is_nil(bundle),
        directory: directory,
        cursor: params["cursor"],
        path: if(is_binary(path), do: path),
        search: "",
        search_results: nil,
        replacement: %{"old_text" => "", "new_text" => ""},
        pending_edit: nil,
        file_error: if(not is_nil(path) and not valid_path?(path), do: :invalid_path)
      )
      |> refresh()

    {:noreply, socket}
  end

  @impl true
  def handle_event("refresh", _params, socket), do: {:noreply, refresh(socket)}

  def handle_event("search", %{"search" => search}, %{assigns: %{bundle: id}} = socket)
      when is_binary(search) and is_binary(id) do
    results = if search != "", do: Projections.search(id, search, 50)
    {:noreply, assign(socket, search: search, search_results: results)}
  end

  def handle_event(
        "replace",
        %{"revision" => revision, "old_text" => old, "new_text" => new},
        %{assigns: %{preview: {:ok, %{revision: revision}}, pending_edit: nil}} = socket
      )
      when is_binary(old) and is_binary(new) do
    %{bundle: bundle, path: path} = socket.assigns
    edit = %{"old_text" => old, "new_text" => new}

    params = %{
      "bundle" => bundle,
      "path" => path,
      "expected_revision" => revision,
      "request_id" => Bundle.identity({bundle, path, revision, edit}),
      "edits" => [edit]
    }

    {:noreply, socket |> assign(:replacement, edit) |> replace(params)}
  end

  def handle_event("replace", _params, socket),
    do: {:noreply, put_flash(socket, :error, gettext("Reload the file before editing."))}

  def handle_event("retry_edit", _params, %{assigns: %{pending_edit: pending}} = socket)
      when is_map(pending),
      do: {:noreply, replace(socket, pending)}

  def handle_event("validate_upload", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :file, ref)}

  def handle_event(
        "upload",
        %{"destination" => destination, "directory" => directory, "bundle" => bundle},
        socket
      )
      when is_binary(destination) do
    case {socket.assigns, uploaded_entries(socket, :file)} do
      {%{bundle: ^bundle, directory: ^directory}, {[_entry], []}} when is_binary(bundle) ->
        [result] =
          consume_uploaded_entries(socket, :file, fn %{path: tmp_path}, entry ->
            name = if destination == "", do: entry.client_name, else: destination
            path = child_path(directory, name)

            result =
              with {:ok, bytes} <- File.read(tmp_path) do
                Files.upload(bundle, path, bytes, MIME.from_path(path))
              end

            {:ok, result}
          end)

        {:noreply, creation_result(socket, result, gettext("File uploaded."))}

      _ ->
        {:noreply, put_flash(socket, :error, gettext("Select a file and wait for it to upload."))}
    end
  end

  def handle_event(
        "copy",
        %{"bundle" => bundle, "path" => path, "destination" => destination},
        socket
      )
      when is_binary(destination) and destination != "" do
    case socket.assigns do
      %{bundle: ^bundle, path: ^path} when is_binary(bundle) ->
        result = Files.copy(bundle, path, destination)
        {:noreply, creation_result(socket, result, gettext("File copied."))}

      _ ->
        {:noreply, put_flash(socket, :error, gettext("Select a file to copy."))}
    end
  end

  def handle_event("delete", %{"bundle" => bundle, "path" => path}, socket) do
    case socket.assigns do
      %{bundle: ^bundle, path: ^path} when is_binary(bundle) ->
        case Files.delete(bundle, path) do
          :ok ->
            {:noreply,
             socket
             |> put_flash(:info, gettext("File deleted."))
             |> push_patch(to: directory_url(bundle, socket.assigns.directory))}

          {:error, error} ->
            {:noreply, put_flash(socket, :error, error_message(error))}
        end

      _ ->
        {:noreply, put_flash(socket, :error, gettext("Select a file to delete."))}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp refresh(socket) do
    %{bundle: id, directory: directory, cursor: cursor, path: path} = socket.assigns
    migration = Migration.status()

    socket = assign(socket, migration: migration)

    if id do
      writable? = migration.legacy_mode != :frozen or migration.target_bundle != id

      socket
      |> assign(
        listing: Files.list(id, directory, cursor),
        index: Reconciler.status(id),
        writable?: writable?
      )
      |> load_file(path)
    else
      assign(socket, listing: nil, index: nil, writable?: false)
    end
  end

  defp load_file(socket, path) do
    %{bundle: id, current_user: actor, file_error: file_error} = socket.assigns

    if path && is_nil(file_error) do
      preview = GaoKnowledge.read(actor, %{"bundle" => id, "path" => path})
      projection = Projections.file(id, path)
      links = if projection, do: Projections.links(projection), else: []
      support = supporting_files(id, path, preview)

      assign(socket,
        preview: preview,
        projection: projection,
        external_index: semantic_status(id, path, projection),
        freshness: freshness(id, projection, preview),
        links: links,
        support: support
      )
    else
      assign(socket,
        preview: nil,
        projection: nil,
        external_index: nil,
        freshness: nil,
        links: [],
        support: nil
      )
    end
  end

  defp supporting_files(id, path, {:ok, _preview}) do
    case KnowledgePath.supporting_directory(path) do
      nil ->
        nil

      prefix ->
        directory = binary_part(prefix, 0, byte_size(prefix) - 1)
        {directory, Files.list(id, directory)}
    end
  end

  defp supporting_files(_id, _path, _preview), do: nil

  defp freshness(_id, nil, _preview), do: gettext("Waiting for projection")

  defp freshness(id, %{revision: revision, kind: kind, body: body}, {:ok, %{revision: token}}) do
    with {:ok, {^id, source}} <- Token.verify(:revision, token),
         ^revision <- Bundle.identity(source) do
      if kind in ["concept", "markdown"] and is_binary(body),
        do: gettext("Current in local search"),
        else: gettext("Current file projection")
    else
      _ -> gettext("Projection is behind the current revision")
    end
  end

  defp freshness(_id, _projection, _preview), do: gettext("Last observed projection")

  defp semantic_status(id, path, %{kind: "concept", body: body}) when is_binary(body),
    do: ExternalIndex.status(id, path)

  defp semantic_status(_id, _path, _projection), do: nil

  defp replace(socket, params) do
    case GaoKnowledge.edit(socket.assigns.current_user, params) do
      {:ok, %{"changed" => changed}} ->
        message =
          if changed,
            do: gettext("Edit saved. Search will update after reconciliation."),
            else: gettext("File already matches the edit.")

        socket
        |> assign(pending_edit: nil, replacement: %{"old_text" => "", "new_text" => ""})
        |> put_flash(:info, message)
        |> refresh()

      {:error, {:operation_pending, _receipt}} ->
        socket
        |> assign(:pending_edit, params)
        |> put_flash(:info, gettext("The edit is pending. Retry to check its result."))

      {:error, error} ->
        socket |> assign(:pending_edit, nil) |> put_flash(:error, error_message(error))
    end
  end

  defp creation_result(socket, {:ok, _receipt}, message),
    do: creation_result(socket, :ok, message)

  defp creation_result(socket, :ok, message) do
    socket |> put_flash(:info, message) |> refresh()
  end

  defp creation_result(socket, {:error, :revision_conflict}, _message),
    do: put_flash(socket, :error, gettext("A file already exists at that path."))

  defp creation_result(socket, {:error, reason}, _message),
    do: put_flash(socket, :error, error_message(reason))

  defp select_bundle([first | _], nil), do: first.id

  defp select_bundle(bundles, id) do
    if Enum.any?(bundles, &(&1.id == id)), do: id
  end

  defp valid_path?(path) do
    KnowledgePath.validate(path) == {:ok, path} and not KnowledgePath.excluded?(path)
  end

  defp child_path("", name), do: name
  defp child_path(directory, name), do: directory <> "/" <> name

  defp parent_directory(path) do
    case :binary.matches(path, "/") do
      [] -> ""
      separators -> binary_part(path, 0, separators |> List.last() |> elem(0))
    end
  end

  defp breadcrumbs(directory) when is_binary(directory) do
    directory
    |> String.split("/", trim: true)
    |> Enum.map_reduce("", fn name, parent ->
      current = child_path(parent, name)
      {{name, current}, current}
    end)
    |> elem(0)
  end

  defp breadcrumbs(_directory), do: []

  defp directory_url(bundle, directory, cursor \\ nil) do
    params = %{bundle: bundle, directory: directory}
    params = if cursor, do: Map.put(params, :cursor, cursor), else: params
    ~p"/gao_knowledge?#{params}"
  end

  defp file_url(bundle, path), do: ~p"/gao_knowledge?#{%{bundle: bundle, path: path}}"

  defp download_url(bundle, path),
    do: ~p"/gao_knowledge/download?#{%{bundle: bundle, path: path}}"

  defp reference_url(bundle, %{"target_path" => path, "kind" => "directory"})
       when is_binary(path),
       do: directory_url(bundle, path)

  defp reference_url(bundle, %{"target_path" => path, "target_kind" => kind})
       when is_binary(path) and is_binary(kind),
       do: file_url(bundle, path)

  defp reference_url(_bundle, _reference), do: nil

  defp migration_label(:legacy), do: gettext("Legacy notes are active")
  defp migration_label(:frozen), do: gettext("Migration in progress")
  defp migration_label(:cutover), do: gettext("Legacy notes are read-only")

  defp migration_sync(:legacy), do: gettext("Sync v1 follows the legacy configuration.")
  defp migration_sync(:frozen), do: gettext("Legacy sync v1 is paused during migration.")

  defp migration_sync(:cutover),
    do: gettext("Legacy sync v1 is disabled for the migrated bundle.")

  defp last_scan(nil), do: gettext("Waiting for first scan")
  defp last_scan(timestamp), do: DateTime.to_iso8601(timestamp)

  defp upload_error(:too_large), do: gettext("Choose a file of up to 32 MiB.")
  defp upload_error(:too_many_files), do: gettext("Choose one file at a time.")
  defp upload_error(_reason), do: gettext("This file could not be uploaded.")

  defp error_message(:revision_conflict),
    do: gettext("The file changed. Refresh and review the source.")

  defp error_message(:missing_match), do: gettext("The original text was not found.")
  defp error_message(:ambiguous_match), do: gettext("The original text appears more than once.")
  defp error_message(:invalid_edit), do: gettext("Enter the exact text to replace.")
  defp error_message(:invalid_path), do: gettext("Enter a valid bundle-relative path.")
  defp error_message(:not_found), do: gettext("File not found.")
  defp error_message(:unsupported_media), do: gettext("Download this file to view its contents.")

  defp error_message(:limit_exceeded),
    do: gettext("This operation exceeds the browser size limit.")

  defp error_message(:directory_changed),
    do: gettext("The directory changed. Open its first page.")

  defp error_message(:migration_frozen),
    do: gettext("Migration has paused changes to this bundle.")

  defp error_message({:filesystem_namespace_conflicts, _details}),
    do: gettext("The path conflicts with an existing file or directory, or is not portable.")

  defp error_message(:filesystem_namespace_not_active),
    do: gettext("Storage changes are paused while the bucket namespace is being validated.")

  defp error_message(reason)
       when reason in [:already_exists, :precondition_failed, :destination_exists],
       do: gettext("A file already exists at that path.")

  defp error_message(_reason), do: gettext("The storage operation could not be completed.")
end
