defmodule GSMLG.AdminWeb.GaoKnowledgeLive.Index do
  use GSMLG.AdminWeb, :live_view

  import GSMLG.AdminWeb.StorageLive.Helpers, only: [format_size: 1]

  alias GSMLG.Accounts.User
  alias GSMLG.GaoKnowledge

  alias GSMLG.GaoKnowledge.{
    Bundle,
    DocumentSource,
    ExternalIndex,
    Files,
    Links,
    Okf,
    Operator,
    Projections,
    Token
  }

  alias GSMLG.GaoKnowledge.Path, as: KnowledgePath

  @default_page_size 50
  @page_sizes [10, 25, 50, 100, 200]

  embed_templates("directory_pagination.html")

  @impl true
  def mount(_params, _session, %{assigns: %{current_user: %User{}}} = socket) do
    {:ok,
     socket
     |> assign(
       page_title: gettext("Gao Knowledge"),
       page_sizes: @page_sizes,
       compact_files?: true
     )
     |> allow_upload(:file, accept: :any, max_entries: 1, max_file_size: 33_554_432)}
  end

  def mount(_params, _session, socket), do: {:ok, redirect(socket, to: ~p"/sign_in")}

  @impl true
  def handle_params(params, _uri, socket) do
    bundles = Bundle.configured()
    bundle = select_bundle(bundles, params["bundle"])
    view = if params["view"] == "files", do: :files, else: :documents

    path =
      if view == :documents && bundle && !Map.has_key?(params, "directory") &&
           !Map.has_key?(params, "path") &&
           Projections.file(bundle, "index.md") do
        "index.md"
      else
        params["path"]
      end

    directory =
      case valid_path?(path) do
        true -> parent_directory(path)
        false -> Map.get(params, "directory", "")
      end

    same_location? =
      bundle && socket.assigns[:bundle] == bundle && socket.assigns[:directory] == directory &&
        socket.assigns[:path] == path && socket.assigns[:view] == view

    size = page_size(params["page_size"])
    socket = assign(socket, page: positive_integer(params["page"], 1), page_size: size)

    if same_location? do
      {:noreply, list_directory(socket)}
    else
      {:noreply,
       socket
       |> assign(
         bundles: bundles,
         bundle: bundle,
         unknown_bundle?: not is_nil(params["bundle"]) and is_nil(bundle),
         directory: directory,
         view: view,
         path: if(is_binary(path), do: path),
         search: "",
         panel: initial_panel(view, path),
         draft: "",
         frontmatter: "",
         filename: "",
         search_results: nil,
         browser_open?: is_nil(path) && socket.assigns[:browser_open?] == true,
         replacement: %{"old_text" => "", "new_text" => ""},
         pending_edit: nil,
         file_error: if(not is_nil(path) and not valid_path?(path), do: :invalid_path)
       )
       |> refresh()}
    end
  end

  @impl true
  def handle_event("toggle_browser", _params, socket),
    do: {:noreply, update(socket, :browser_open?, &(!&1))}

  def handle_event("toggle_file_density", _params, socket),
    do: {:noreply, update(socket, :compact_files?, &(!&1))}

  def handle_event("change_directory_page", %{"current" => current}, socket) do
    {:noreply,
     patch_directory_page(socket, positive_integer(current, 1), socket.assigns.page_size)}
  end

  def handle_event("change_directory_page_size", %{"page_size" => size}, socket) do
    {:noreply, patch_directory_page(socket, 1, page_size(size))}
  end

  def handle_event("refresh", _params, %{assigns: %{panel: :edit}} = socket),
    do: {:noreply, socket}

  def handle_event("refresh", _params, socket), do: {:noreply, refresh(socket)}

  def handle_event(
        "panel",
        %{"panel" => panel},
        %{assigns: %{writable?: true, pending_edit: nil}} = socket
      )
      when panel in ["new", "upload"] do
    {:noreply,
     assign(socket,
       panel: if(panel == "new", do: :new, else: :upload),
       draft: "",
       frontmatter: "",
       filename: ""
     )}
  end

  def handle_event("read", _params, %{assigns: %{view: :files, panel: :upload}} = socket) do
    socket =
      Enum.reduce(socket.assigns.uploads.file.entries, socket, fn entry, socket ->
        cancel_upload(socket, :file, entry.ref)
      end)

    {:noreply, assign(socket, panel: :browse)}
  end

  def handle_event("read", _params, socket),
    do:
      {:noreply,
       socket
       |> assign(panel: initial_panel(socket.assigns.view, socket.assigns.path))
       |> refresh()}

  def handle_event(
        "edit_document",
        _params,
        %{assigns: %{writable?: true, preview: {:ok, preview}, pending_edit: nil}} = socket
      ) do
    if editable?(preview) do
      fields = DocumentSource.fields(socket.assigns.path, preview.text)

      {:noreply,
       assign(socket,
         panel: :edit,
         draft: fields.body,
         frontmatter: fields.frontmatter,
         split_frontmatter?: fields.split?
       )}
    else
      {:noreply, put_flash(socket, :error, gettext("Use exact replacement for this file."))}
    end
  end

  def handle_event(event, %{"frontmatter" => value}, socket)
      when event in ["create_document", "save_document"] and not is_binary(value),
      do: {:noreply, put_flash(socket, :error, error_message(:invalid_frontmatter))}

  def handle_event(
        "create_document",
        %{"filename" => name, "body" => body} = params,
        %{assigns: %{bundle: bundle, directory: dir, writable?: true, panel: :new}} = socket
      )
      when is_binary(name) and is_binary(body) do
    yaml = Map.get(params, "frontmatter", "")
    name = String.trim(name)
    path = child_path(dir, if(String.ends_with?(name, ".md"), do: name, else: name <> ".md"))

    result =
      if name == "" or String.ends_with?(name, "/") do
        {:error, :invalid_path}
      else
        with {:ok, source} <- DocumentSource.create(path, yaml, body) do
          Files.upload(bundle, path, source, "text/markdown")
        end
      end

    case result do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Document created."))
         |> push_patch(to: file_url(bundle, path, socket.assigns.page_size))}

      {:error, _} ->
        {:noreply,
         socket
         |> assign(filename: name, draft: body, frontmatter: yaml)
         |> creation_result(result, nil)}
    end
  end

  def handle_event(
        "save_document",
        %{"revision" => rev, "body" => body} = params,
        %{
          assigns: %{
            preview: {:ok, %{revision: rev} = preview},
            writable?: true,
            panel: :edit,
            pending_edit: nil
          }
        } = socket
      )
      when is_binary(body) do
    if editable?(preview) do
      %{path: path, frontmatter: original_yaml} = socket.assigns
      yaml = Map.get(params, "frontmatter", original_yaml)
      socket = assign(socket, draft: body, frontmatter: yaml)

      source =
        if String.ends_with?(path, ".md"),
          do: DocumentSource.edit(path, preview.text, yaml, body),
          else: {:ok, preserve_newlines(body, preview.text)}

      case source do
        {:ok, text} ->
          {:noreply, submit_edit(socket, rev, %{"old_text" => preview.text, "new_text" => text})}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, error_message(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, gettext("Use exact replacement for this file."))}
    end
  end

  def handle_event("save_document", _params, socket),
    do: {:noreply, put_flash(socket, :error, error_message(:revision_conflict))}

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
    edit = %{"old_text" => old, "new_text" => new}
    {:noreply, socket |> assign(:replacement, edit) |> submit_edit(revision, edit)}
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

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp refresh(socket) do
    if id = socket.assigns.bundle do
      socket
      |> list_directory()
      |> assign(
        writable?: match?({:ok, %{state: :active}}, Operator.run(["namespace-status", id]))
      )
      |> load_file(if socket.assigns.view == :documents, do: socket.assigns.path)
    else
      assign(socket, listing: nil, writable?: false)
    end
  end

  defp initial_panel(:files, _path), do: :browse
  defp initial_panel(:documents, nil), do: :new
  defp initial_panel(:documents, _path), do: :read

  attr(:id, :string, required: true)
  attr(:body, :string, required: true)
  attr(:yaml, :string, required: true)
  attr(:show_yaml, :boolean, required: true)
  attr(:new_document, :boolean, default: false)

  defp document_inputs(assigns) do
    ~H"""
    <label :if={@show_yaml} for={@id <> "-yaml"}>{gettext("YAML frontmatter")}</label>
    <textarea
      :if={@show_yaml}
      id={@id <> "-yaml"}
      name="frontmatter"
      rows="4"
      spellcheck="false"
      class="knowledge-yaml"
      placeholder={if @new_document, do: "type: Note"}
    >{@yaml}</textarea>
    <p :if={@new_document} class="text-xs text-on-surface-variant">
      {gettext("New concepts default to type Note and use the file name as their title.")}
    </p>
    <label for={@id}>{gettext("Markdown")}</label>
    <.dm_markdown_input
      id={@id}
      name="body"
      value={@body}
      phx-hook="FormElementHook"
      aria-label={gettext("Markdown")}
      theme="auto"
      resize="vertical"
      live_preview
      debounce={250}
      class="knowledge-markdown-editor"
    >
      <:bottom_start></:bottom_start>
    </.dm_markdown_input>
    """
  end

  defp list_directory(socket) do
    %{bundle: id, directory: directory, page: page, page_size: size} = socket.assigns

    case Files.directory_page(id, directory, page: page, page_size: size) do
      {:ok, result} ->
        assign(socket,
          page: result.page,
          listing: {:ok, result},
          titles:
            if(socket.assigns.view == :documents,
              do: Projections.titles(id, result.files),
              else: %{}
            )
        )

      {:error, _reason} = error ->
        assign(socket, listing: error, titles: %{})
    end
  end

  defp patch_directory_page(socket, page, size) do
    %{bundle: bundle, directory: directory, path: path, view: view} = socket.assigns
    location = if path, do: %{path: path}, else: %{directory: directory}
    push_patch(socket, to: workspace_url(bundle, location, size, page, view))
  end

  defp page_size(value) do
    case positive_integer(value, @default_page_size) do
      size when size in @page_sizes -> size
      _ -> @default_page_size
    end
  end

  defp positive_integer(value, default) when is_binary(value) and byte_size(value) <= 10 do
    case Integer.parse(value) do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end

  defp positive_integer(_, default), do: default

  defp load_file(socket, path) do
    %{bundle: id, current_user: actor, file_error: file_error} = socket.assigns

    if path && is_nil(file_error) do
      preview =
        GaoKnowledge.read(actor, %{
          "bundle" => id,
          "path" => path,
          "line_count" => 10_000,
          "max_bytes" => 131_072
        })

      projection = Projections.file(id, path)
      links = if projection, do: Projections.links(projection), else: []
      support = supporting_files(id, path, preview)

      document =
        case preview do
          {:ok, %{text: text}} -> if String.ends_with?(path, ".md"), do: Okf.parse(path, text)
          _ -> nil
        end

      assign(socket,
        document: document,
        preview: preview,
        projection: projection,
        external_index: semantic_status(id, path, projection),
        freshness: freshness(id, projection, preview),
        links: links,
        support: support
      )
    else
      assign(socket,
        document: nil,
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

  defp document_heading_visible?(%{body: body}, title, :read) when is_binary(body) do
    first_line = body |> String.trim_leading() |> String.split("\n", parts: 2) |> hd()
    String.trim_trailing(first_line) == "# " <> title
  end

  defp document_heading_visible?(_document, _title, _panel), do: false

  defp markdown_urls(bundle, path, links) do
    fn document ->
      MDEx.Document.append_steps(document,
        knowledge_links: fn parsed ->
          MDEx.Document.update_nodes(
            parsed,
            fn node -> is_struct(node, MDEx.Link) or is_struct(node, MDEx.Image) end,
            fn node ->
              url = preview_url(bundle, path, node, links)

              if url, do: %{node | url: url}, else: %MDEx.Text{literal: node.url}
            end
          )
        end
      )
    end
  end

  defp preview_url(bundle, path, node, links) do
    case Links.resolve(path, node.url) do
      {:ok, %{path: target, directory?: directory?}} ->
        cond do
          is_struct(node, MDEx.Image) ->
            download_url(bundle, target)

          directory? ->
            directory_url(bundle, target)

          Enum.any?(links, &(&1["target_path"] == target and &1["kind"] == "directory")) ->
            directory_url(bundle, target)

          true ->
            file_url(bundle, target)
        end

      {:external, :uri} ->
        if is_struct(node, MDEx.Link) and
             URI.parse(node.url).scheme in ["http", "https", "mailto"],
           do: node.url

      _ ->
        nil
    end
  end

  defp editable?(%{truncated: false, text: source}) do
    # A browser textarea normalizes line endings. Mixed files retain the exact editor.
    normalized = String.replace(source, "\r\n", "")

    not String.contains?(normalized, "\r") and
      not (String.contains?(source, "\r\n") and String.contains?(normalized, "\n"))
  end

  defp editable?(_), do: false

  defp preserve_newlines(body, source) do
    body = String.replace(body, "\r\n", "\n")
    if String.contains?(source, "\r\n"), do: String.replace(body, "\n", "\r\n"), else: body
  end

  defp submit_edit(socket, revision, edit) do
    %{bundle: bundle, path: path} = socket.assigns

    replace(socket, %{
      "bundle" => bundle,
      "path" => path,
      "expected_revision" => revision,
      "request_id" => Bundle.identity({bundle, path, revision, edit}),
      "edits" => [edit]
    })
  end

  defp replace(socket, params) do
    case GaoKnowledge.edit(socket.assigns.current_user, params) do
      {:ok, %{"changed" => changed}} ->
        message =
          if changed,
            do: gettext("Edit saved. Search will update after reconciliation."),
            else: gettext("File already matches the edit.")

        socket
        |> assign(
          panel: :read,
          draft: "",
          pending_edit: nil,
          replacement: %{"old_text" => "", "new_text" => ""}
        )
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
    socket = if socket.assigns.view == :files, do: assign(socket, panel: :browse), else: socket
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

  defp directory_url(bundle, directory, size \\ @default_page_size, view \\ :documents),
    do: workspace_url(bundle, %{directory: directory}, size, 1, view)

  defp file_url(bundle, path, size \\ @default_page_size, page \\ 1),
    do: workspace_url(bundle, %{path: path}, size, page, :documents)

  defp view_url(bundle, directory, path, size, page, view) do
    location =
      cond do
        path -> %{path: path}
        directory == "" -> %{}
        true -> %{directory: directory}
      end

    workspace_url(bundle, location, size, page, view)
  end

  defp workspace_url(bundle, location, size, page, view) do
    params = Map.put(location, :bundle, bundle)
    params = if view == :files, do: Map.put(params, :view, "files"), else: params
    params = if size == @default_page_size, do: params, else: Map.put(params, :page_size, size)
    params = if page == 1, do: params, else: Map.put(params, :page, page)
    ~p"/gao_knowledge?#{params}"
  end

  defp finder_entries({:ok, page}) do
    folders =
      Enum.map(page.directories, fn path ->
        %{path: path, folder?: true, kind: gettext("Folder"), size: nil, modified_at: nil}
      end)

    files =
      Enum.map(page.files, fn path ->
        details = Map.fetch!(page.file_details, path)
        Map.merge(details, %{path: path, folder?: false, kind: finder_kind(path)})
      end)

    folders ++ files
  end

  defp finder_entries(_listing), do: []

  defp finder_kind(path) do
    case MIME.from_path(path) do
      "text/markdown" -> gettext("Markdown document")
      "application/pdf" -> gettext("PDF document")
      "image/" <> _ -> gettext("Image")
      "audio/" <> _ -> gettext("Audio")
      "video/" <> _ -> gettext("Video")
      "text/" <> _ -> gettext("Text document")
      _ -> gettext("File")
    end
  end

  defp finder_modified(%DateTime{} = value), do: Calendar.strftime(value, "%Y-%m-%d %H:%M UTC")
  defp finder_modified(nil), do: "—"

  defp download_url(bundle, path),
    do: ~p"/gao_knowledge/download?#{%{bundle: bundle, path: path}}"

  defp reference_url(bundle, %{"target_path" => path, "kind" => "directory"})
       when is_binary(path),
       do: directory_url(bundle, path)

  defp reference_url(bundle, %{"target_path" => path, "target_kind" => kind})
       when is_binary(path) and is_binary(kind),
       do: file_url(bundle, path)

  defp reference_url(_bundle, _reference), do: nil

  defp upload_error(:too_large), do: gettext("Choose a file of up to 32 MiB.")
  defp upload_error(:too_many_files), do: gettext("Choose one file at a time.")
  defp upload_error(_reason), do: gettext("This file could not be uploaded.")

  defp error_message(:revision_conflict),
    do: gettext("The file changed. Refresh and review the source.")

  defp error_message(:missing_match), do: gettext("The original text was not found.")
  defp error_message(:ambiguous_match), do: gettext("The original text appears more than once.")

  defp error_message(:invalid_frontmatter),
    do: gettext("Check the YAML frontmatter and the fields allowed for this document.")

  defp error_message(:invalid_edit), do: gettext("Enter the exact text to replace.")
  defp error_message(:invalid_path), do: gettext("Enter a valid bundle-relative path.")
  defp error_message(:not_found), do: gettext("File not found.")
  defp error_message(:unsupported_media), do: gettext("Download this file to view its contents.")

  defp error_message(:limit_exceeded),
    do: gettext("This operation exceeds the browser size limit.")

  defp error_message(:directory_changed),
    do: gettext("The directory changed. Refresh the file browser.")

  defp error_message(:bucket_not_found),
    do: gettext("Create the configured ESS bucket to open this library.")

  defp error_message({:filesystem_namespace_conflicts, _details}),
    do: gettext("The path conflicts with an existing file or directory, or is not portable.")

  defp error_message(:filesystem_namespace_not_active),
    do: gettext("Storage changes are paused while the bucket namespace is being validated.")

  defp error_message(reason)
       when reason in [:already_exists, :precondition_failed, :destination_exists],
       do: gettext("A file already exists at that path.")

  defp error_message(_reason), do: gettext("The storage operation could not be completed.")
end
