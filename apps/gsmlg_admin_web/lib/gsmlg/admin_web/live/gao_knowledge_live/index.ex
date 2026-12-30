defmodule GSMLG.AdminWeb.GaoKnowledgeLive.Index do
  use GSMLG.AdminWeb, :live_view

  import GSMLG.AdminWeb.StorageLive.Helpers, only: [format_size: 1]

  alias GSMLG.Accounts.User
  alias GSMLG.AdminWeb.GaoKnowledgeLive.{Finder, Folders}
  alias GSMLG.GaoKnowledge

  alias GSMLG.GaoKnowledge.{
    Bundle,
    DocumentSource,
    Files,
    Links,
    Okf,
    Operator,
    Projections,
    Token
  }

  alias GSMLG.GaoKnowledge.Path, as: KnowledgePath

  @empty_search %{term: "", type: "", tag: ""}
  @default_page_size 50
  @page_sizes [10, 25, 50, 100, 200]

  embed_templates("directory_pagination.html")
  embed_templates("folder_sidebar.html")
  embed_templates("folder_browser.html")
  embed_templates("browser_toolbar.html")
  embed_templates("entry_checkbox.html")
  embed_templates("browser_pagination.html")
  embed_templates("workspace_search.html")

  @impl true
  def mount(_params, _session, %{assigns: %{current_user: %User{}}} = socket) do
    {:ok,
     socket
     |> assign(
       page_title: gettext("Gao Knowledge"),
       page_sizes: @page_sizes,
       compact_files?: true,
       file_busy?: false
     )
     |> allow_upload(:file,
       accept: :any,
       max_entries: 1,
       max_file_size: 33_554_432,
       chunk_size: 65_536,
       writer: &GSMLG.AdminWeb.UploadWriter.writer/3
     )}
  end

  def mount(_params, _session, socket), do: {:ok, redirect(socket, to: ~p"/sign_in")}

  @impl true
  def handle_params(params, _uri, socket) do
    bundles = Bundle.configured()
    bundle = select_bundle(bundles, params["bundle"])
    view = if params["view"] == "files", do: :icons, else: :split

    path =
      if view == :split && bundle && !Map.has_key?(params, "directory") &&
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

    same_directory? =
      bundle && socket.assigns[:bundle] == bundle && socket.assigns[:directory] == directory

    same_location? =
      same_directory? && socket.assigns[:path] == path && socket.assigns[:view] == view

    size = page_size(params["page_size"])

    socket =
      assign(socket,
        page: positive_integer(params["page"], 1),
        page_size: size,
        folder_action: nil
      )

    socket =
      if bundle && socket.assigns[:bundle] == bundle do
        socket
      else
        assign(socket,
          search: @empty_search,
          tag_names: Projections.tag_names(bundle),
          search_results: nil,
          search_size: @default_page_size
        )
      end

    if same_location? do
      {:noreply, list_directory(socket)}
    else
      {:noreply,
       socket
       |> assign(
         bundles: bundles,
         folder_page: if(same_directory?, do: socket.assigns.folder_page, else: 1),
         folder_size: socket.assigns[:folder_size] || size,
         bundle: bundle,
         unknown_bundle?: not is_nil(params["bundle"]) and is_nil(bundle),
         directory: directory,
         view: view,
         path: if(is_binary(path), do: path),
         panel: initial_panel(path),
         draft: "",
         frontmatter: "",
         filename: "",
         browser_open?: false,
         pending_edit: nil,
         file_error: if(not is_nil(path) and not valid_path?(path), do: :invalid_path)
       )
       |> refresh()
       |> maybe_edit_on_open()}
    end
  end

  @impl true
  def handle_event("toggle_browser", _params, socket),
    do: {:noreply, update(socket, :browser_open?, &(!&1))}

  def handle_event("change_folder_page", %{"current" => current}, socket) do
    {:noreply, socket |> assign(folder_page: positive_integer(current, 1)) |> list_folders()}
  end

  def handle_event("change_folder_page_size", %{"page_size" => size}, socket) do
    {:noreply, socket |> assign(folder_page: 1, folder_size: page_size(size)) |> list_folders()}
  end

  def handle_event("toggle_file_density", _params, socket),
    do: {:noreply, update(socket, :compact_files?, &(!&1))}

  def handle_event("change_directory_page", %{"current" => current}, socket) do
    {:noreply,
     patch_directory_page(socket, positive_integer(current, 1), socket.assigns.page_size)}
  end

  def handle_event("change_directory_page_size", %{"page_size" => size}, socket) do
    {:noreply, patch_directory_page(socket, 1, page_size(size))}
  end

  def handle_event(
        "folder_" <> event,
        params,
        %{
          assigns: %{
            view: :split,
            folder_listing: {:ok, page},
            writable?: true,
            file_busy?: false,
            panel: panel
          }
        } = socket
      )
      when panel in [:browse, :read] do
    {:noreply, Folders.handle(event, params, page, socket)}
  end

  def handle_event(
        "finder_" <> event,
        params,
        %{
          assigns: %{
            panel: :browse,
            listing: {:ok, page},
            writable?: true,
            file_busy?: false
          }
        } = socket
      ) do
    page =
      case {event, socket.assigns.folder_listing} do
        {"drop", {:ok, %{snapshot: snapshot, directories: folders}}}
        when snapshot == page.snapshot ->
          %{page | directories: folders}

        _ ->
          page
      end

    case {event, params} do
      {"row_action", %{"action" => "edit", "path" => path}} ->
        {:noreply, open_editor(socket, page, path)}

      _ ->
        {:noreply, Finder.handle(event, params, page, socket)}
    end
  end

  def handle_event("refresh", _params, %{assigns: %{panel: panel}} = socket)
      when panel in [:edit, :new],
      do: {:noreply, socket}

  def handle_event("refresh", _params, socket), do: {:noreply, refresh(socket)}

  def handle_event(
        "panel",
        %{"panel" => panel},
        %{
          assigns: %{
            panel: :browse,
            listing: {:ok, _},
            writable?: true,
            file_busy?: false,
            pending_edit: nil
          }
        } = socket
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

  def handle_event("read", _params, %{assigns: %{panel: :upload}} = socket) do
    socket =
      Enum.reduce(socket.assigns.uploads.file.entries, socket, fn entry, socket ->
        cancel_upload(socket, :file, entry.ref)
      end)

    {:noreply, assign(socket, panel: initial_panel(socket.assigns.path))}
  end

  def handle_event("read", _params, socket),
    do:
      {:noreply,
       socket
       |> assign(panel: initial_panel(socket.assigns.path))
       |> refresh()}

  def handle_event(
        "edit_document",
        _params,
        %{assigns: %{writable?: true, preview: {:ok, preview}, pending_edit: nil}} = socket
      ) do
    {:noreply, begin_edit(socket, preview)}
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
         |> clear_draft(draft_snapshot(params))
         |> put_flash(:info, gettext("Document created."))
         |> push_patch(to: file_url(bundle, path, socket.assigns.page_size, socket.assigns.view))}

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
          else: {:ok, DocumentSource.restore_newlines(body, preview.text)}

      case source do
        {:ok, text} ->
          {:noreply,
           save_edit(socket, %{
             document: text,
             revision: rev,
             draft_snapshot: draft_snapshot(params)
           })}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, error_message(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, error_message(:limit_exceeded))}
    end
  end

  def handle_event("save_document", _params, socket),
    do: {:noreply, put_flash(socket, :error, error_message(:revision_conflict))}

  def handle_event("search", %{"search" => term} = params, socket) do
    filters = %{term: term, tag: Map.get(params, "tag", ""), type: Map.get(params, "type", "")}

    if Enum.all?(Map.values(filters), &is_binary/1) do
      search = Map.new(filters, fn {key, value} -> {key, String.trim(value)} end)
      {:noreply, socket |> assign(:search, search) |> search_page(1)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("clear_search", _params, socket),
    do: {:noreply, assign(socket, search: @empty_search, search_results: nil)}

  def handle_event("change_search_page", %{"current" => page}, socket),
    do: {:noreply, search_page(socket, positive_integer(page, 1))}

  def handle_event("change_search_size", %{"page_size" => size}, socket),
    do: {:noreply, socket |> assign(:search_size, page_size(size)) |> search_page(1)}

  def handle_event("retry_edit", _params, %{assigns: %{pending_edit: pending}} = socket)
      when is_map(pending),
      do: {:noreply, save_edit(socket, pending)}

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
              GSMLG.Storage.UploadSlots.run(:transfer, fn ->
                GSMLG.Storage.UploadDisk.hold(tmp_path, fn ->
                  Files.upload_file(bundle, path, tmp_path, MIME.from_path(path))
                end)
              end)

            {:ok, result}
          end)

        {:noreply, creation_result(socket, result, gettext("File uploaded."))}

      _ ->
        {:noreply, put_flash(socket, :error, gettext("Select a file and wait for it to upload."))}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:folder_action, result, socket) do
    socket = assign(socket, :file_busy?, false)
    %{bundle: bundle, page_size: size, view: view} = socket.assigns

    case Folders.finish(socket, result) do
      {:navigate, location, socket} ->
        {:noreply, push_patch(socket, to: workspace_url(bundle, location, size, 1, view))}

      {:refresh, socket} when is_binary(bundle) ->
        {:noreply, list_directory(socket)}

      {_, socket} ->
        {:noreply, socket}
    end
  end

  def handle_async(:file_action, result, socket) do
    socket = socket |> assign(:file_busy?, false) |> Finder.finish(result)
    {:noreply, if(socket.assigns.bundle, do: list_directory(socket), else: socket)}
  end

  defp search_page(socket, page) do
    %{bundle: bundle, search: filters, search_size: size} = socket.assigns

    results =
      if filters != @empty_search, do: Projections.search_page(bundle, filters, page, size)

    assign(socket, :search_results, results)
  end

  defp refresh(socket) do
    if id = socket.assigns.bundle do
      socket
      |> list_directory()
      |> assign(
        writable?: match?({:ok, %{state: :active}}, Operator.run(["namespace-status", id]))
      )
      |> load_file(socket.assigns.path)
    else
      assign(socket, listing: nil, folder_listing: nil, writable?: false)
    end
  end

  defp initial_panel(nil), do: :browse
  defp initial_panel(_path), do: :read

  attr(:id, :string, required: true)
  attr(:body, :string, required: true)
  attr(:yaml, :string, required: true)
  attr(:show_yaml, :boolean, required: true)
  attr(:new_document, :boolean, default: false)

  defp document_inputs(assigns) do
    ~H"""
    <label :if={@show_yaml} for={@id <> "-yaml"}>{gettext("YAML frontmatter")}</label>
    <.dm_code_engine
      :if={@show_yaml}
      id={@id <> "-yaml"}
      name="frontmatter"
      language="yaml"
      theme="duskmoon"
      value={@yaml}
      aria-label={gettext("YAML frontmatter")}
      class="knowledge-yaml"
      wrap
    />
    <p :if={@new_document} class="text-xs text-on-surface-variant">
      {gettext("New concepts default to type Note and use the file name as their title.")}
    </p>
    <label for={@id}>{gettext("Markdown")}</label>
    <%!-- TODO(upstream): duskmoon-dev/duskmoon-web#13 Verify link contrast in Write after automatic theme switching is fixed. --%>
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

  defp draft_key(user, bundle, panel, path, directory) do
    location = if panel == :new, do: directory, else: path
    Bundle.identity({user.id, Bundle.backend_identity(bundle), panel, location})
  end

  defp draft_snapshot(%{"draft_snapshot" => snapshot})
       when is_binary(snapshot) and byte_size(snapshot) in 1..128,
       do: snapshot

  defp draft_snapshot(_params), do: nil

  defp clear_draft(%{assigns: %{panel: panel} = assigns} = socket, snapshot)
       when panel in [:new, :edit] and is_binary(snapshot) do
    key = draft_key(assigns.current_user, assigns.bundle, panel, assigns.path, assigns.directory)
    push_event(socket, "knowledge-draft-saved", %{key: key, snapshot: snapshot})
  end

  defp clear_draft(socket, _snapshot), do: socket

  attr(:id, :string, required: true)

  defp draft_status(assigns) do
    ~H"""
    <div
      id={@id}
      phx-update="ignore"
      class="knowledge-draft-status"
      data-draft-status
      data-leave={gettext("Leave this editor? Your draft will stay in this tab.")}
      data-discard={gettext("Discard your unsaved changes?")}
      data-stale={
        gettext(
          "The file has changed since this draft was written. Load your draft into the editor for review? Saving will replace the current contents."
        )
      }
      data-saved={gettext("Draft saved in this tab")}
      data-unavailable={
        gettext("The browser could not save this draft. Save your changes before leaving.")
      }
      data-lost={gettext("The browser could not save a copy. Leave and lose your changes?")}
    >
      <span role="status" data-draft-message></span>
      <div data-draft-options hidden>
        <span>{gettext("There is an unsaved draft in this tab.")}</span>
        <button type="button" class="btn btn-sm btn-primary" data-draft-restore>{gettext(
          "Restore draft"
        )}</button>
        <button type="button" class="btn btn-sm btn-ghost" data-draft-discard>{gettext(
          "Discard draft"
        )}</button>
      </div>
    </div>
    """
  end

  defp list_directory(socket) do
    socket = socket |> Finder.reset() |> list_folders()
    %{bundle: id, directory: directory, page: page, page_size: size, view: view} = socket.assigns
    kind = if view == :split, do: :files, else: :all

    case Files.directory_page(id, directory, page: page, page_size: size, kind: kind) do
      {:ok, result} ->
        titles =
          if view == :split and socket.assigns.panel == :browse,
            do: Projections.titles(id, result.files),
            else: %{}

        assign(socket, page: result.page, listing: {:ok, result}, titles: titles)

      {:error, _reason} = error ->
        assign(socket, listing: error, titles: %{})
    end
  end

  defp list_folders(%{assigns: %{view: :split, bundle: id}} = socket) when is_binary(id) do
    %{directory: directory, folder_page: page, folder_size: size} = socket.assigns

    case Files.directory_page(id, directory, page: page, page_size: size, kind: :directories) do
      {:ok, result} -> assign(socket, folder_page: result.page, folder_listing: {:ok, result})
      {:error, _} = error -> assign(socket, folder_listing: error)
    end
  end

  defp list_folders(socket), do: assign(socket, folder_listing: nil)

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
      preview = GaoKnowledge.read_document(actor, id, path)

      projection = Projections.file(id, path)

      document =
        case preview do
          {:ok, %{text: text}} -> if String.ends_with?(path, ".md"), do: Okf.parse(path, text)
          _ -> nil
        end

      assign(socket,
        document: document,
        preview: preview,
        freshness: freshness(id, projection, preview),
        links: if(document && projection, do: Projections.links(projection), else: [])
      )
    else
      assign(socket, document: nil, preview: nil, freshness: nil, links: [])
    end
  end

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

  defp document_heading_visible?(%{body: body}, title, :read) when is_binary(body) do
    first_line = body |> String.trim_leading() |> String.split("\n", parts: 2) |> hd()
    String.trim_trailing(first_line) == "# " <> title
  end

  defp document_heading_visible?(_document, _title, _panel), do: false

  defp markdown_urls(bundle, path, links, view, size) do
    fn document ->
      MDEx.Document.append_steps(document,
        knowledge_links: fn parsed ->
          MDEx.Document.update_nodes(
            parsed,
            fn node -> is_struct(node, MDEx.Link) or is_struct(node, MDEx.Image) end,
            fn node ->
              url = preview_url({bundle, path, links, view, size}, node)

              if url, do: %{node | url: url}, else: %MDEx.Text{literal: node.url}
            end
          )
        end
      )
    end
  end

  defp preview_url({bundle, path, links, view, size}, node) do
    case Links.resolve(path, node.url) do
      {:ok, %{path: target, directory?: directory?, fragment: fragment}} ->
        cond do
          is_struct(node, MDEx.Image) ->
            download_url(bundle, target)

          directory? ->
            directory_url(bundle, target, size, view)

          Enum.any?(links, &(&1["target_path"] == target and &1["kind"] == "directory")) ->
            directory_url(bundle, target, size, view)

          target == path and fragment not in [nil, ""] ->
            heading_fragment(fragment)

          true ->
            file_url(bundle, target, size, view) <> heading_fragment(fragment)
        end

      {:external, :uri} ->
        if is_struct(node, MDEx.Link) and
             URI.parse(node.url).scheme in ["http", "https", "mailto"],
           do: node.url

      _ ->
        nil
    end
  end

  defp heading_fragment(fragment) when fragment in [nil, ""], do: ""

  defp heading_fragment(fragment),
    do: "#knowledge-" <> URI.encode(fragment, &URI.char_unreserved?/1)

  defp markdown_sanitizer do
    headers = Map.new(~w(h1 h2 h3 h4 h5 h6), &{&1, ["id"]})
    Keyword.put(MDEx.Document.default_sanitize_options(), :add_tag_attributes, headers)
  end

  defp open_editor(socket, page, path) do
    %{bundle: bundle, page_size: size, view: view} = socket.assigns

    if path in page.files do
      socket
      |> assign(:edit_on_open, {bundle, path})
      |> push_patch(to: file_url(bundle, path, size, view, page.page))
    else
      socket
    end
  end

  defp maybe_edit_on_open(socket) do
    target = socket.assigns[:edit_on_open]
    socket = assign(socket, :edit_on_open, nil)

    case socket.assigns do
      %{bundle: id, path: path, writable?: true, preview: {:ok, preview}}
      when target == {id, path} ->
        begin_edit(socket, preview)

      _ ->
        socket
    end
  end

  defp begin_edit(socket, preview) do
    if editable?(preview) do
      fields = DocumentSource.fields(socket.assigns.path, preview.text)

      assign(socket,
        panel: :edit,
        draft: fields.body,
        frontmatter: fields.frontmatter,
        split_frontmatter?: fields.split?
      )
    else
      put_flash(socket, :error, error_message(:limit_exceeded))
    end
  end

  defp editable?(%{truncated: false, text: text}) when is_binary(text), do: true
  defp editable?(_), do: false

  defp save_edit(socket, %{document: text, revision: revision} = params) do
    %{current_user: actor, bundle: bundle, path: path} = socket.assigns

    case GaoKnowledge.save_document(actor, bundle, path, revision, text) do
      {:ok, %{"changed" => changed}} ->
        message =
          if changed,
            do: gettext("Edit saved. Search will update after reconciliation."),
            else: gettext("File already matches the edit.")

        socket
        |> clear_draft(params[:draft_snapshot])
        |> assign(panel: :read, draft: "", pending_edit: nil)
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
    socket = assign(socket, panel: initial_panel(socket.assigns.path))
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

  defp directory_url(bundle, directory, size, view, page \\ 1),
    do: workspace_url(bundle, %{directory: directory}, size, page, view)

  defp file_url(bundle, path, size, view, page \\ 1),
    do: workspace_url(bundle, %{path: path}, size, page, view)

  defp split_url(bundle, directory, nil, size), do: directory_url(bundle, directory, size, :split)
  defp split_url(bundle, _directory, path, size), do: file_url(bundle, path, size, :split)

  defp settings_url(nil, _, _, _, _, _), do: ~p"/gao_knowledge/settings"

  defp settings_url(bundle, directory, path, size, page, view) do
    location = if path, do: %{path: path}, else: %{directory: directory}
    ~p"/gao_knowledge/settings?#{workspace_params(bundle, location, size, page, view)}"
  end

  defp workspace_url(bundle, location, size, page, view),
    do: ~p"/gao_knowledge?#{workspace_params(bundle, location, size, page, view)}"

  defp workspace_params(bundle, location, size, page, view) do
    params = Map.put(location, :bundle, bundle)
    params = if view == :icons, do: Map.put(params, :view, "files"), else: params
    params = if size == @default_page_size, do: params, else: Map.put(params, :page_size, size)
    if page == 1, do: params, else: Map.put(params, :page, page)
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

  defp file_icon(path) do
    case MIME.from_path(path) do
      "text/markdown" -> "ui:file-markdown"
      "application/pdf" -> "ui:file-pdf"
      "image/" <> _ -> "ui:file-image"
      "audio/" <> _ -> "ui:file-audio"
      "video/" <> _ -> "ui:file-video"
      "application/zip" -> "ui:file-archive"
      "application/json" -> "ui:file-json"
      "text/" <> _ -> "ui:text"
      _ -> "ui:file"
    end
  end

  defp finder_modified(%DateTime{} = value), do: Calendar.strftime(value, "%Y-%m-%d %H:%M UTC")
  defp finder_modified(nil), do: "—"

  defp download_url(bundle, path),
    do: ~p"/gao_knowledge/download?#{%{bundle: bundle, path: path}}"

  defp upload_error(:too_large), do: gettext("Choose a file of up to 32 MiB.")
  defp upload_error(:too_many_files), do: gettext("Choose one file at a time.")

  defp upload_error({:writer_failure, :upload_capacity}),
    do: gettext("Temporary storage is full. Try again later.")

  defp upload_error(_reason), do: gettext("This file could not be uploaded.")

  defp error_message(:revision_conflict),
    do: gettext("The file changed. Refresh and review the source.")

  defp error_message(:invalid_frontmatter),
    do: gettext("Check the YAML frontmatter and the fields allowed for this document.")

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
