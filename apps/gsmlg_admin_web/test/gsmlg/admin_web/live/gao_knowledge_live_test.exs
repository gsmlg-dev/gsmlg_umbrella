defmodule GSMLG.AdminWeb.GaoKnowledgeLiveTest do
  use GSMLG.AdminWeb.ConnCase, async: false

  import GSMLG.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GSMLG.AdminWeb.Guardian, as: AdminGuardian
  alias GSMLG.GaoKnowledge.{Bundle, Files, Okf, Projections, Reconciler}

  @secret_key_base String.duplicate("a", 64)

  test "the file browser and downloads require an admin session", %{conn: conn} do
    conn = with_secret_key_base(conn)

    assert {:error, {:redirect, %{to: "/sign_in"}}} = live(conn, "/gao_knowledge")
    assert {:error, {:redirect, %{to: "/sign_in"}}} = live(conn, "/gao_knowledge/settings")

    assert conn
           |> get("/gao_knowledge/download", %{"bundle" => "manual", "path" => "index.md"})
           |> redirected_to() == "/sign_in"
  end

  test "an empty installation shows setup without retired note state", %{conn: conn} do
    configure_bundles(%{enabled: false, bundles: []})

    conn = authenticate(conn)
    {:ok, view, _html} = live(conn, "/gao_knowledge")

    assert has_element?(view, "h1", "Gao Knowledge")

    assert has_element?(
             view,
             ".knowledge-mark svg[data-icon='brand:gsmlg-umbrella-gao-knowledge']"
           )

    refute has_element?(view, "#knowledge-migration")
    assert has_element?(view, "#knowledge-bundles-empty", "Connect a knowledge library")
    refute has_element?(view, "#knowledge-upload")

    {:ok, settings, _} =
      view |> element("#knowledge-settings") |> render_click() |> follow_redirect(conn)

    assert has_element?(settings, "#knowledge-settings-page", "Connect a knowledge library")
    refute has_element?(settings, "[phx-click=backup]")
  end

  test "an authenticated download rejects an unknown bundle", %{conn: conn} do
    assert conn
           |> authenticate()
           |> get("/gao_knowledge/download", %{"bundle" => "unknown", "path" => "index.md"})
           |> response(404) == "File not found"
  end

  @tag :external
  test "browses and manages real bundle files with revision-checked edits", %{conn: conn} do
    id = configure_real_bundle()

    path = "projects/one % 中.md"
    directory = "projects/one % 中"

    source =
      "---\r\ntype: Note\r\ntitle: Example\r\n---\r\nOriginal\r\n[Missing](missing.svg)\r\n"

    assert {:ok, _} = Files.upload(id, path, source, "text/markdown")
    assert {:ok, _} = Files.upload(id, directory <> "/diagram.png", <<0, 1, 2>>, "image/png")
    assert {:ok, :more} = Reconciler.step(id, force: true)
    assert {:ok, :idle} = Reconciler.step(id)

    conn = authenticate(conn)
    url = ~p"/gao_knowledge?#{%{bundle: id, path: path}}"
    {:ok, view, _html} = live(conn, url)
    {:ok, other, _html} = live(conn, url)

    assert has_element?(view, "#knowledge-file h2", "Example")
    assert has_element?(view, ".knowledge-file-path", path)
    assert has_element?(view, "#knowledge-file", "Current in local search")
    assert has_element?(view, ".knowledge-reading a", "Missing")

    assert [%{"raw_target" => "missing.svg", "diagnostic" => "broken_link"}] =
             Projections.links(Projections.file(id, path))

    refute has_element?(view, "#knowledge-source")
    refute has_element?(view, "#knowledge-replace")
    refute has_element?(view, "#knowledge-supporting-files")
    refute has_element?(view, "#knowledge-references")

    for title <- [
          "Source and diagnostics",
          "Replace exact text",
          "File metadata",
          "Supporting directory",
          "References"
        ] do
      refute has_element?(view, "#knowledge-file summary, #knowledge-file h3", title)
    end

    refute has_element?(view, "#knowledge-copy")
    refute has_element?(view, ~s(button[phx-click="delete"]))
    refute has_element?(view, "summary", "Copy or delete file")

    for editor <- [view, other], do: editor |> element("#knowledge-edit") |> render_click()

    result =
      view
      |> form("#knowledge-editor")
      |> render_submit(%{body: "Replacement\n[Missing](missing.svg)\n"})

    assert result =~ "Edit saved."
    assert has_element?(view, "#knowledge-file", "Projection is behind the current revision")

    conflict = other |> form("#knowledge-editor") |> render_submit(%{body: "Stale edit"})

    assert conflict =~ "The file changed."

    expected = String.replace(source, "Original", "Replacement")
    download = get(conn, ~p"/gao_knowledge/download?#{%{bundle: id, path: path}}")
    assert response(download, 200) == expected
    assert [disposition] = get_resp_header(download, "content-disposition")
    assert disposition =~ "one%20%25%20%E4%B8%AD.md"

    assert {:ok, :idle} = Reconciler.step(id)
    render_click(view, "refresh")
    assert has_element?(view, "#knowledge-file", "Current in local search")

    assert view
           |> form("#knowledge-search", %{search: "Replacement"})
           |> render_submit() =~ "Example"

    refute has_element?(view, "#knowledge-upload-action")
    view |> element("#knowledge-back-folder") |> render_click()

    view
    |> element("#knowledge-file-list .data-grid-toolbar-actions #knowledge-upload-action")
    |> render_click()

    file =
      file_input(view, "#knowledge-upload", :file, [
        %{last_modified: 0, name: "manual.txt", content: "upload bytes", type: "text/plain"}
      ])

    assert render_upload(file, "manual.txt") =~ "100%"
    assert view |> form("#knowledge-upload") |> render_submit() =~ "File uploaded."
    assert {:ok, %{bytes: "upload bytes"}} = Files.download(id, "projects/manual.txt")

    render_patch(view, ~p"/gao_knowledge?#{%{bundle: id, path: "projects/manual.txt"}}")
    assert has_element?(view, "pre#knowledge-source", "upload bytes")
    refute has_element?(view, ".knowledge-reading")
    view |> element("#knowledge-edit") |> render_click()
    assert has_element?(view, "#knowledge-editor textarea[name=body]", "upload bytes")
    refute has_element?(view, "#knowledge-editor [name=frontmatter]")
    view |> form("#knowledge-editor", body: "edited bytes") |> render_submit()
    assert has_element?(view, "pre#knowledge-source", "edited bytes")
    assert {:ok, %{bytes: "edited bytes"}} = Files.download(id, "projects/manual.txt")

    assert :ok = Files.copy(id, path, "projects/copy.md")
    assert {:ok, %{bytes: ^expected}} = Files.download(id, "projects/copy.md")

    assert :ok = Files.delete(id, path)
    render_patch(view, ~p"/gao_knowledge?#{%{bundle: id, directory: "projects"}}")
    assert {:error, :not_found} = Files.download(id, path)
    assert {:ok, %{bytes: <<0, 1, 2>>}} = Files.download(id, directory <> "/diagram.png")
  end

  @tag :external
  test "writes Markdown in an empty library, reads the rendered document and protects a stale draft",
       %{conn: conn} do
    id = configure_real_bundle()
    conn = authenticate(conn)
    {:ok, view, _} = live(conn, "/gao_knowledge")

    assert has_element?(view, "#knowledge-directory", "No subfolders")
    assert has_element?(view, "#knowledge-file-list", "This folder is empty.")
    refute has_element?(view, "#knowledge-create")
    view |> element("#knowledge-new-action") |> render_click()
    refute has_element?(view, "#knowledge-page-size-form")
    refute has_element?(view, "#knowledge-directory-pagination")
    assert has_element?(view, "#knowledge-browser-toggle[aria-expanded=false]")
    view |> element("#knowledge-browser-toggle") |> render_click()
    assert has_element?(view, "#knowledge-sidebar[data-open=true]")
    body = "# Meeting log\n\n[Agenda](agenda.md)"

    assert_yaml_input(view, "knowledge-create", "")

    assert_markdown_input(view, "knowledge-create", "knowledge-draft", "")

    view
    |> form("#knowledge-create", filename: "meeting")
    |> render_submit(%{frontmatter: "type: Note", body: body})

    url = ~p"/gao_knowledge?#{%{bundle: id, path: "meeting.md"}}"
    assert_patch(view, url)
    assert has_element?(view, ".markdown-body h1", "Meeting log")
    assert {:ok, %{bytes: original}} = Files.download(id, "meeting.md")

    assert %{kind: :concept, frontmatter: %{"type" => "Note", "title" => "meeting"}} =
             Okf.parse("meeting.md", original)

    assert has_element?(
             view,
             ~s(.markdown-body a[href="#{~p"/gao_knowledge?#{%{bundle: id, path: "agenda.md"}}"}"]),
             "Agenda"
           )

    assert {:ok, other, _} = live(conn, url)
    for editor <- [view, other], do: editor |> element("#knowledge-edit") |> render_click()

    updated = "# Decisions\n\nAgreed on Thursday."
    assert_markdown_input(view, "knowledge-editor", "knowledge-editor-body", body)
    view |> form("#knowledge-editor") |> render_submit(%{body: updated})
    assert has_element?(view, ".markdown-body h1", "Decisions")

    assert other |> form("#knowledge-editor") |> render_submit(%{body: "My unsaved draft"}) =~
             "The file changed."

    assert_markdown_input(other, "knowledge-editor", "knowledge-editor-body", "My unsaved draft")
    expected = String.replace(original, body, updated)
    assert {:ok, %{bytes: ^expected}} = Files.download(id, "meeting.md")
    scan(id)

    assert view |> form("#knowledge-search", search: "Thursday") |> render_submit() =~
             "meeting.md"

    refute has_element?(view, "#knowledge-new-action")
    view |> element("#knowledge-back-folder") |> render_click()
    view |> element("#knowledge-file-list #knowledge-new-action") |> render_click()

    assert view
           |> form("#knowledge-create", filename: "meeting.md")
           |> render_submit(%{frontmatter: "type: Note", body: "Duplicate"}) =~ "already exists"

    assert {:ok, %{bytes: ^expected}} = Files.download(id, "meeting.md")
  end

  @tag :external
  @tag :knowledge_draft
  test "draft acknowledgements identify only successful submissions and ignore invalid identities",
       %{conn: conn} do
    id = configure_real_bundle()
    {:ok, view, _} = live(authenticate(conn), "/gao_knowledge")
    view |> element("#knowledge-new-action") |> render_click()
    create_key = draft_form_key(view, "knowledge-create")

    view
    |> form("#knowledge-create", filename: "snapshot")
    |> render_submit(%{body: "Created", draft_snapshot: "create-snapshot"})

    assert_push_event(view, "knowledge-draft-saved", %{
      key: ^create_key,
      snapshot: "create-snapshot"
    })

    view |> element("#knowledge-edit") |> render_click()
    edit_key = draft_form_key(view, "knowledge-editor")
    assert edit_key != create_key

    view
    |> form("#knowledge-editor")
    |> render_submit(%{
      body: "Unsaved",
      frontmatter: "type: [",
      draft_snapshot: "failed-snapshot"
    })

    assert has_element?(view, "#knowledge-editor")
    refute_push_event(view, "knowledge-draft-saved", %{})

    view
    |> form("#knowledge-editor")
    |> render_submit(%{body: "Saved", frontmatter: "type: Note", draft_snapshot: "edit-snapshot"})

    assert_push_event(view, "knowledge-draft-saved", %{key: ^edit_key, snapshot: "edit-snapshot"})

    for {snapshot, n} <-
          Enum.with_index([nil, "", String.duplicate("a", 129), %{"invalid" => "id"}]) do
      view |> element("#knowledge-edit") |> render_click()
      params = %{body: "Saved without acknowledgement #{n}"}
      params = if is_nil(snapshot), do: params, else: Map.put(params, :draft_snapshot, snapshot)
      assert view |> form("#knowledge-editor") |> render_submit(params) =~ "Edit saved."
      refute_push_event(view, "knowledge-draft-saved", %{})
    end

    assert {:ok, %{bytes: bytes}} = Files.download(id, "snapshot.md")
    assert bytes =~ "Saved without acknowledgement 3"
  end

  @tag :external
  test "switches between folder-only split navigation and Finder icons, then opens and closes files",
       %{conn: conn} do
    id = configure_real_bundle()
    filename = "one % 中.md"
    path = "docs/" <> filename
    source = "---\ntype: Note\ntitle: Concept title\n---\n# Example body\n"
    image = <<0, 1, 2>>

    upload(id, "index.md", "# Library index\n")
    upload(id, path, source)
    upload(id, "docs/one % 中/diagram.png", image)
    upload(id, "docs/one % 中/metadata.json", "{}")
    upload(id, "docs/one % 中/backup.zip", "PK")
    scan(id)

    conn = authenticate(conn)
    {:ok, view, _} = live(conn, ~p"/gao_knowledge?#{%{bundle: id}}")

    assert has_element?(view, "#knowledge-file .markdown-body h1", "Library index")
    assert has_element?(view, "#knowledge-layout[phx-hook=KnowledgeSplitPane]")

    assert has_element?(
             view,
             "#knowledge-splitter[role=separator][aria-orientation=vertical][tabindex='0']"
           )

    assert has_element?(view, "#knowledge-sidebar a", "docs")
    refute has_element?(view, "#knowledge-sidebar a", "index.md")
    refute has_element?(view, "#knowledge-sidebar #knowledge-search")
    view |> element("#knowledge-view-files") |> render_click()
    assert_directory_patch(view, %{view: "files", directory: "", path: nil})

    refute has_element?(
             view,
             "#knowledge-sidebar, #knowledge-splitter, #knowledge-browser-toggle"
           )

    assert has_element?(view, "#knowledge-finder .knowledge-folder-icon")
    assert has_element?(view, "#knowledge-new-action svg[data-icon='ui:file-add']")
    assert has_element?(view, "#knowledge-select-page svg[data-icon='ui:select-all']")

    assert has_element?(
             view,
             "#knowledge-finder .knowledge-file-icon svg[data-icon='ui:file-markdown']"
           )

    refute has_element?(view, "[data-icon-missing], [data-icon-provider]")
    assert has_element?(view, "#knowledge-finder a", "index.md")
    refute has_element?(view, "#knowledge-file")
    refute has_element?(view, "#knowledge-create")

    view |> element("#knowledge-finder a", "docs") |> render_click()
    assert_directory_patch(view, %{view: "files", directory: "docs"})
    assert has_element?(view, "#knowledge-finder a", filename)
    refute has_element?(view, "#knowledge-finder a", "Concept title")

    view |> element("#knowledge-finder a", filename) |> render_click()
    assert_directory_patch(view, %{view: "files", path: path})
    assert has_element?(view, "#knowledge-view-files[aria-current=page]")
    refute has_element?(view, "#knowledge-sidebar")
    assert has_element?(view, "#knowledge-file h2", "Concept title")
    assert has_element?(view, "#knowledge-file .markdown-body h1", "Example body")
    refute has_element?(view, "#knowledge-finder")

    download_url = ~p"/gao_knowledge/download?#{%{bundle: id, path: path}}"
    assert has_element?(view, "#knowledge-file a[href='#{download_url}']", "Download")
    assert conn |> get(download_url) |> response(200) == source

    view |> element("#knowledge-back-folder") |> render_click()
    assert_directory_patch(view, %{view: "files", directory: "docs", path: nil})
    assert has_element?(view, "#knowledge-finder a", filename)

    attachment_directory = "docs/one % 中"

    attachment_directory_url =
      ~p"/gao_knowledge?#{%{bundle: id, directory: attachment_directory, view: "files"}}"

    view
    |> element("#knowledge-finder a[href='#{attachment_directory_url}']")
    |> render_click()

    assert_directory_patch(view, %{view: "files", directory: attachment_directory})
    assert has_element?(view, "#knowledge-finder a", "diagram.png")

    assert has_element?(view, "[aria-label='Parent folder'] svg[data-icon='ui:folder-up']")

    for icon <- ~w(ui:file-image ui:file-json ui:file-archive) do
      assert has_element?(
               view,
               "#knowledge-finder .knowledge-file-icon svg[data-icon='#{icon}']"
             )
    end

    image_url =
      ~p"/gao_knowledge/download?#{%{bundle: id, path: attachment_directory <> "/diagram.png"}}"

    assert conn |> get(image_url) |> response(200) == image

    view |> element("#knowledge-finder nav a", "Root") |> render_click()
    assert_directory_patch(view, %{view: "files", directory: ""})
    assert has_element?(view, "#knowledge-finder a", "index.md")

    view |> element("#knowledge-view-documents") |> render_click()
    assert_directory_patch(view, %{view: nil, directory: ""})
    assert has_element?(view, "#knowledge-directory")
    assert has_element?(view, "#knowledge-files a", "index.md")
    refute has_element?(view, "#knowledge-files a", "docs")
    render_hook(view, "finder_drop", %{source: "index.md", destination: "docs"})
    assert has_element?(view, "#knowledge-file-operation input[value='docs']")
    view |> element("[phx-click=finder_cancel]") |> render_click()
    refute has_element?(view, "#knowledge-finder")
    view |> element("#knowledge-directory a", "docs") |> render_click()
    assert has_element?(view, "#knowledge-file-list a", filename)
    refute has_element?(view, "#knowledge-create")
    view |> element("#knowledge-files a", filename) |> render_click()
    assert has_element?(view, "#knowledge-file h2", "Concept title")
    assert has_element?(view, "#knowledge-sidebar")
    view |> element("#knowledge-back-folder") |> render_click()
    assert has_element?(view, "#knowledge-files a", filename)
  end

  @tag :external
  test "keeps the file view across directory pages and page-size changes", %{conn: conn} do
    id = configure_real_bundle()
    upload_numbered_documents(id, "docs/", 12)
    upload(id, "index.md", "# Library index")

    url = ~p"/gao_knowledge?#{%{bundle: id, view: "files"}}"
    {:ok, view, _} = conn |> authenticate() |> live(url)
    assert has_element?(view, "#knowledge-finder a", "index.md")
    refute has_element?(view, "#knowledge-file")
    refute has_element?(view, "#knowledge-create")

    assert has_element?(view, "#knowledge-finder ul#knowledge-files.knowledge-icons")
    refute has_element?(view, "#knowledge-finder table, #knowledge-finder-density")

    view |> element("#knowledge-finder a", "docs") |> render_click()
    assert_directory_patch(view, %{view: "files", directory: "docs"})
    assert_directory_range(view, 1, 12, 12)

    view |> form("#knowledge-directory-pagination-size", page_size: "10") |> render_change()
    assert_directory_patch(view, %{view: "files", directory: "docs", page_size: "10"})
    assert_directory_range(view, 1, 10, 12)
    refute has_element?(view, "#knowledge-finder a", "entry-11.md")

    view |> element("#knowledge-directory-pagination .pagination-next") |> render_click()
    assert_directory_patch(view, %{view: "files", directory: "docs", page: "2", page_size: "10"})
    assert_directory_range(view, 11, 12, 12)
    assert has_element?(view, "#knowledge-finder a", "entry-11.md")
    assert has_element?(view, "#knowledge-finder a", "entry-12.md")
    refute has_element?(view, "#knowledge-finder a", "entry-10.md")

    view |> element("#knowledge-files a", "entry-11.md") |> render_click()

    assert_directory_patch(view, %{
      view: "files",
      path: "docs/entry-11.md",
      page: "2",
      page_size: "10"
    })

    assert has_element?(view, "#knowledge-file")
    view |> element("#knowledge-back-folder") |> render_click()
    assert_directory_patch(view, %{view: "files", directory: "docs", page: "2", page_size: "10"})
    assert_directory_range(view, 11, 12, 12)

    view |> element("#knowledge-new-action") |> render_click()

    view
    |> form("#knowledge-create", filename: "named")
    |> render_submit(%{body: "[Other](entry-12.md)"})

    assert_directory_patch(view, %{view: "files", path: "docs/named.md", page_size: "10"})
    assert has_element?(view, "#knowledge-view-files[aria-current=page]")

    target =
      ~p"/gao_knowledge?#{%{bundle: id, path: "docs/entry-12.md", view: "files", page_size: 10}}"

    assert has_element?(view, ~s(#knowledge-file .markdown-body a[href="#{target}"]), "Other")
  end

  @tag :external
  test "split mode paginates folders and files independently", %{conn: conn} do
    id = configure_real_bundle()
    upload_numbered_documents(id, "", 26)
    upload_folders(id, 23)
    scan(id)

    {:ok, view, _} =
      conn |> authenticate() |> live(~p"/gao_knowledge?#{%{bundle: id, directory: ""}}")

    assert has_element?(view, "#knowledge-page-size-form label")
    assert has_element?(view, "#knowledge-page-size-form[phx-change=change_folder_page_size]")
    assert has_element?(view, "#knowledge-page-size-form option[value='50'][selected]")

    assert view
           |> render()
           |> Floki.parse_document!()
           |> Floki.find("#knowledge-page-size-form select[name=page_size] option")
           |> Floki.attribute("value") == ["10", "25", "50", "100", "200"]

    assert directory_entry_count(view) == 23
    assert_directory_range(view, 1, 26, 26)
    refute has_element?(view, "#knowledge-folder-pagination")
    refute has_element?(view, "#knowledge-sidebar a", ".md")

    assert has_element?(
             view,
             "#knowledge-file-list.table-compact .data-grid-viewport[tabindex='0']"
           )

    assert has_element?(view, "#knowledge-finder-density svg[data-icon='ui:row-density']")
    view |> element("#knowledge-finder-density[aria-pressed='true']") |> render_click()
    assert has_element?(view, "#knowledge-finder-density[aria-pressed='false']")
    refute has_element?(view, "#knowledge-file-list.table-compact")
    view |> form("#knowledge-page-size-form", page_size: "10") |> render_change()
    assert directory_entry_count(view) == 10
    assert has_element?(view, "#knowledge-directory", "folder-01")
    refute has_element?(view, "#knowledge-directory", "folder-11")
    assert has_element?(view, "#knowledge-folder-pagination .pagination-prev[disabled]")
    view |> element("#knowledge-folder-pagination .pagination-next") |> render_click()
    assert has_element?(view, "#knowledge-directory", "folder-11")
    assert has_element?(view, "#knowledge-folder-range", "11–20 of 23")
    assert_directory_range(view, 1, 26, 26)
    view |> form("#knowledge-directory-pagination-size", page_size: "10") |> render_change()
    assert_directory_patch(view, %{page: "1", page_size: "10"})
    view |> element("#knowledge-directory-pagination .pagination-next") |> render_click()
    assert_directory_patch(view, %{page: "2", page_size: "10"})
    assert_directory_range(view, 11, 20, 26)
    assert has_element?(view, "#knowledge-folder-range", "11–20 of 23")
    view |> element("#knowledge-folder-pagination .pagination-next") |> render_click()
    assert directory_entry_count(view) == 3
    assert has_element?(view, "#knowledge-folder-pagination .pagination-next[disabled]")
    assert_directory_range(view, 11, 20, 26)
    view |> form("#knowledge-page-size-form", page_size: "50") |> render_change()
    assert directory_entry_count(view) == 23
    refute has_element?(view, "#knowledge-folder-pagination")
  end

  @tag :external
  test "opens a directory page from its URL and retains page size across folders", %{conn: conn} do
    id = configure_real_bundle()
    upload_numbered_documents(id, "docs/", 12)
    scan(id)

    url = ~p"/gao_knowledge?#{%{bundle: id, directory: "docs", page: 2, page_size: 10}}"
    {:ok, view, _} = conn |> authenticate() |> live(url)

    assert has_element?(view, "#knowledge-files tbody tr:nth-child(2)")
    assert has_element?(view, "#knowledge-files", "entry-11.md")
    assert has_element?(view, "#knowledge-files", "entry-12.md")
    refute has_element?(view, "#knowledge-files", "entry-01.md")
    assert_directory_range(view, 11, 12, 12)
    assert has_element?(view, "#knowledge-directory-pagination-size option[value='10'][selected]")

    view |> element("#knowledge-sidebar nav a", "Root") |> render_click()
    assert_directory_patch(view, %{directory: "", page: "1", page_size: "10"})
    assert has_element?(view, "#knowledge-directory", "docs")
    refute has_element?(view, "#knowledge-directory-pagination")

    view |> element("#knowledge-directory a", "docs") |> render_click()
    assert_directory_patch(view, %{directory: "docs", page: "1", page_size: "10"})
    assert has_element?(view, "#knowledge-files tbody tr:nth-child(10)")
    assert has_element?(view, "#knowledge-files", "entry-01.md")
    refute has_element?(view, "#knowledge-files", "entry-11.md")
    assert_directory_range(view, 1, 10, 12)
  end

  @tag :external
  test "sidebar pagination preserves the open document, stale draft and expanded mobile browser",
       %{
         conn: conn
       } do
    id = configure_real_bundle()
    upload_numbered_documents(id, "", 1)
    upload_folders(id, 26)
    scan(id)
    conn = authenticate(conn)
    path = "entry-01.md"
    url = ~p"/gao_knowledge?#{%{bundle: id, path: path, page_size: 10}}"
    {:ok, view, _} = live(conn, url)
    {:ok, other, _} = live(conn, url)
    for editor <- [view, other], do: editor |> element("#knowledge-edit") |> render_click()

    other
    |> form("#knowledge-editor")
    |> render_submit(%{frontmatter: "", body: "Saved elsewhere"})

    draft = "My unsaved Markdown draft"
    draft_yaml = "type: Note\nx-draft: keep me"

    assert view
           |> form("#knowledge-editor")
           |> render_submit(%{frontmatter: draft_yaml, body: draft}) =~ "The file changed."

    view |> element("#knowledge-browser-toggle") |> render_click()
    assert has_element?(view, "#knowledge-sidebar[data-open=true]")
    view |> element("#knowledge-folder-pagination .pagination-next") |> render_click()
    assert has_element?(view, "#knowledge-folder-range", "11–20 of 26")
    assert has_element?(view, ".knowledge-file-path", path)
    assert_markdown_input(view, "knowledge-editor", "knowledge-editor-body", draft)
    assert_yaml_input(view, "knowledge-editor", draft_yaml)
    assert has_element?(view, "#knowledge-sidebar[data-open=true]")
    assert has_element?(view, "#knowledge-browser-toggle[aria-expanded=true]")

    view |> form("#knowledge-page-size-form", page_size: "25") |> render_change()
    assert has_element?(view, "#knowledge-folder-range", "1–25 of 26")
    assert has_element?(view, ".knowledge-file-path", path)
    assert_markdown_input(view, "knowledge-editor", "knowledge-editor-body", draft)
    assert_yaml_input(view, "knowledge-editor", draft_yaml)
    assert has_element?(view, "#knowledge-sidebar[data-open=true]")
    assert {:ok, %{bytes: "Saved elsewhere"}} = Files.download(id, path)
  end

  @tag :external
  test "edits YAML separately from Markdown while preserving authored fields and CRLF bytes", %{
    conn: conn
  } do
    id = configure_real_bundle()

    yaml =
      "type: Note\r\ntitle: \"Authored title\"\r\nx-extra:\r\n  owner: \"Ada: <b>中文</b>\"\r\n# author comment\r\n"

    source = "---\r\n" <> yaml <> "---\r\nOriginal\r\n"
    upload(id, "authored.md", source)
    scan(id)

    {:ok, view, _} =
      conn |> authenticate() |> live(~p"/gao_knowledge?#{%{bundle: id, path: "authored.md"}}")

    assert_yaml_block(view, yaml)
    refute has_element?(view, "#knowledge-frontmatter b")
    view |> element("#knowledge-edit") |> render_click()
    assert_yaml_input(view, "knowledge-editor", yaml)
    assert_markdown_input(view, "knowledge-editor", "knowledge-editor-body", "Original\r\n")

    view
    |> form("#knowledge-editor")
    |> render_submit(%{frontmatter: String.replace(yaml, "\r\n", "\n"), body: "Revised\n"})

    expected = String.replace(source, "Original", "Revised")
    assert {:ok, %{bytes: ^expected}} = Files.download(id, "authored.md")

    view |> element("#knowledge-edit") |> render_click()

    revised_yaml =
      yaml |> String.replace("\r\n", "\n") |> String.replace("Authored title", "New title")

    view
    |> form("#knowledge-editor")
    |> render_submit(%{frontmatter: revised_yaml, body: "Revised\n"})

    expected = String.replace(expected, "Authored title", "New title")
    assert {:ok, %{bytes: ^expected}} = Files.download(id, "authored.md")
    assert has_element?(view, "#knowledge-file h2", "New title")
    assert_yaml_block(view, revised_yaml)
  end

  @tag :external
  test "invalid YAML preserves the draft and cannot create or replace stored bytes", %{conn: conn} do
    id = configure_real_bundle()
    conn = authenticate(conn)
    {:ok, view, _} = live(conn, ~p"/gao_knowledge?#{%{bundle: id}}")
    invalid_yaml = "type: [unterminated"
    view |> element("#knowledge-new-action") |> render_click()

    view
    |> form("#knowledge-create", filename: "invalid")
    |> render_submit(%{frontmatter: invalid_yaml, body: "Unsaved new document"})

    assert {:error, :not_found} = Files.download(id, "invalid.md")
    assert_yaml_input(view, "knowledge-create", invalid_yaml)
    assert_markdown_input(view, "knowledge-create", "knowledge-draft", "Unsaved new document")

    upload(id, "existing.md", "Existing bytes")
    scan(id)
    render_patch(view, ~p"/gao_knowledge?#{%{bundle: id, path: "existing.md"}}")
    view |> element("#knowledge-edit") |> render_click()

    view
    |> form("#knowledge-editor")
    |> render_submit(%{frontmatter: invalid_yaml, body: "Unsaved edit"})

    assert {:ok, %{bytes: "Existing bytes"}} = Files.download(id, "existing.md")
    assert_yaml_input(view, "knowledge-editor", invalid_yaml)
    assert_markdown_input(view, "knowledge-editor", "knowledge-editor-body", "Unsaved edit")
  end

  @tag :external
  test "editing plain and reserved Markdown does not invent frontmatter or concept semantics", %{
    conn: conn
  } do
    id = configure_real_bundle()
    paths = ["plain.md", "index.md", "log.md", "docs/index.md", "docs/log.md"]
    for path <- paths, do: upload(id, path, "Original\n")
    scan(id)
    conn = authenticate(conn)

    for path <- paths do
      {:ok, view, _} = live(conn, ~p"/gao_knowledge?#{%{bundle: id, path: path}}")
      refute has_element?(view, "#knowledge-frontmatter")
      view |> element("#knowledge-edit") |> render_click()
      assert_markdown_input(view, "knowledge-editor", "knowledge-editor-body", "Original\n")
      view |> form("#knowledge-editor") |> render_submit(%{frontmatter: "", body: "Revised\n"})
      assert {:ok, %{bytes: "Revised\n"}} = Files.download(id, path)
      assert %{frontmatter_status: :absent} = parsed = Okf.parse(path, "Revised\n")
      refute parsed.kind == :concept
    end
  end

  @tag :external
  test "resolves observed directories and metadata through stored projections and navigation", %{
    conn: conn
  } do
    id = configure_real_bundle()

    source = """
    ---
    type: Note
    sources:
      - resource: LICENSE
      - resource: all queries in project X
      - resource: CC-BY-4.0
      - resource: ./missing
    ---
    [Docs](docs) [Slash](docs/) [Root](/docs) [Reserved](index.md) [Case](Docs)
    """

    upload(id, "note.md", source)
    upload(id, "docs/a.md", "---\ntype: Note\n---\n")
    upload(id, "LICENSE", "license bytes")
    upload(id, "index.md", "---\nlicense: LICENSE\n---\n")
    scan(id)
    file = Projections.file(id, "note.md")
    revision = file.revision

    # Upgrade a pre-repair row whose old parser omitted the bare metadata path.
    GSMLG.Repo.query!("DELETE FROM gao_knowledge_links WHERE file_id = $1", [file.id])
    file |> Ecto.Changeset.change(projection_version: 0) |> GSMLG.Repo.update!()
    scan(id)
    assert %{revision: ^revision, projection_version: 1} = Projections.file(id, "note.md")

    assert [
             %{"kind" => "directory", "directory?" => true, "target_path" => "docs"},
             %{"kind" => "directory", "directory?" => true, "target_path" => "docs"},
             %{"kind" => "directory", "directory?" => true, "target_path" => "docs"},
             %{"kind" => "file", "target_kind" => "index"},
             %{"kind" => "broken", "target_path" => "Docs"},
             %{"kind" => "file", "target_kind" => "asset", "target_path" => "LICENSE"},
             %{"kind" => "descriptor", "diagnostic" => nil},
             %{"kind" => "broken", "diagnostic" => "broken_link"}
           ] = Projections.links(file)

    assert [%{"kind" => "file", "target_path" => "LICENSE"}] =
             Projections.links(Projections.file(id, "index.md"))

    assert Projections.file(id, "license") == nil
    assert Projections.links(%{file | bucket_generation: "retired-generation"}) == []
    scan = GSMLG.Repo.get!(GSMLG.GaoKnowledge.State.Scan, id)
    scan |> Ecto.Changeset.change(identity: "other-generation") |> GSMLG.Repo.update!()

    assert Enum.all?(Projections.links(file), fn reference ->
             reference["target_kind"] == nil and reference["diagnostic"] == nil
           end)

    GSMLG.Repo.get!(GSMLG.GaoKnowledge.State.Scan, id)
    |> Ecto.Changeset.change(identity: scan.identity)
    |> GSMLG.Repo.update!()

    conn = authenticate(conn)
    {:ok, view, _html} = live(conn, ~p"/gao_knowledge?#{%{bundle: id, path: "note.md"}}")
    directory_url = ~p"/gao_knowledge?#{%{bundle: id, directory: "docs"}}"

    for label <- ["Docs", "Slash", "Root"] do
      assert has_element?(view, ".knowledge-reading a[href='#{directory_url}']", label)
    end

    render_patch(view, directory_url)
    assert has_element?(view, "a", "a.md")

    assert :ok = Files.delete(id, "docs/a.md")
    assert {:ok, :more} = Reconciler.step(id, force: true)
    assert List.last(Projections.links(file))["kind"] == "unresolved"
    scan(id)
    assert Projections.file(id, "note.md").revision == revision
    assert [%{"kind" => "broken"} | _] = Projections.links(file)

    upload(id, "docs", "ordinary file")
    upload(id, "missing", "created after source projection")
    scan(id)
    assert Projections.file(id, "note.md").revision == revision
    references = Projections.links(file)
    assert hd(references)["kind"] == "file"
    assert List.last(references)["kind"] == "file"

    assert :ok = Files.delete(id, "docs")
    upload(id, "docs/b.md", "new directory descendant")
    scan(id)
    assert [%{"kind" => "directory"} | _] = Projections.links(file)
  end

  @tag :external
  test "reserved Markdown renders shared images inline and deletion preserves the supporting directory",
       %{
         conn: conn
       } do
    id = configure_real_bundle()
    upload(id, "index.md", "---\nlicense: Apache-2.0\n---\n![Image](index/image.png)")
    upload(id, "index/image.png", <<0, 1, 2>>)
    upload(id, "other.md", "---\ntype: Note\n---\n![Shared](index/image.png)")
    scan(id)

    conn = authenticate(conn)
    {:ok, view, _html} = live(conn, "/gao_knowledge")
    assert has_element?(view, ".knowledge-file-path", "index.md")
    image_url = ~p"/gao_knowledge/download?#{%{bundle: id, path: "index/image.png"}}"
    assert has_element?(view, ".knowledge-reading img[src='#{image_url}']")
    refute has_element?(view, "#knowledge-supporting-files")
    refute has_element?(view, "#knowledge-references")

    assert [
             %{"origin" => "image", "kind" => "file", "target_path" => "index/image.png"},
             %{"origin" => ["license"], "kind" => "descriptor", "raw_target" => "Apache-2.0"}
           ] = Projections.links(Projections.file(id, "index.md"))

    refute has_element?(view, "#knowledge-copy")
    refute has_element?(view, ~s(button[phx-click="delete"]))
    assert :ok = Files.delete(id, "index.md")
    render_patch(view, ~p"/gao_knowledge?#{%{bundle: id, directory: ""}}")
    assert {:error, :not_found} = Files.download(id, "index.md")
    assert {:ok, %{bytes: <<0, 1, 2>>}} = Files.download(id, "index/image.png")
    scan(id)

    assert [%{"kind" => "file", "target_path" => "index/image.png"}] =
             Projections.links(Projections.file(id, "other.md"))
  end

  @tag :external
  test "oversized notes warn before the partial body without exposing source or editing", %{
    conn: conn
  } do
    id = configure_real_bundle()
    source = "# Large note\n\n" <> String.duplicate("a line of text\n", 280_000) <> "last line"
    upload(id, "large.md", source)

    {:ok, view, _} =
      conn |> authenticate() |> live(~p"/gao_knowledge?#{%{bundle: id, path: "large.md"}}")

    assert has_element?(view, "#knowledge-file [role=status]", "Partial preview")
    assert has_element?(view, "[role=status] + .knowledge-reading h1", "Large note")
    refute has_element?(view, ".knowledge-reading", "last line")
    refute has_element?(view, "#knowledge-edit, #knowledge-source, #knowledge-replace")
    assert has_element?(view, "#knowledge-file a", "Download")
  end

  @tag :external
  test "long documents use a complete CAS editor, retain drafts and preserve heading fragments",
       %{conn: conn} do
    id = configure_real_bundle()

    body =
      "## Part\n\n[Here](#part) [Other](other.md#%E4%B8%AD%E6%96%87)\n\n" <>
        String.duplicate("The quick brown fox jumps over the lazy dog.\r\n", 10_200) <>
        "final line"

    yaml = "---\ntype: Note\ntitle: Original\n---\n"
    upload(id, "long.md", yaml <> body)
    upload(id, "other.md", "## 中文\n")
    scan(id)
    url = ~p"/gao_knowledge?#{%{bundle: id, path: "long.md"}}"
    {:ok, view, _} = live(authenticate(conn), url)
    assert has_element?(view, ".knowledge-reading h2#knowledge-part")
    assert has_element?(view, ".knowledge-reading a[href='#knowledge-part']", "Here")

    assert has_element?(
             view,
             ".knowledge-reading a[href*='other.md#knowledge-%E4%B8%AD%E6%96%87']",
             "Other"
           )

    assert has_element?(view, ".knowledge-reading", "final line")
    refute has_element?(view, "#knowledge-source")
    view |> element("#knowledge-edit") |> render_click()
    assert has_element?(view, "#knowledge-editor[phx-hook=KnowledgeDraft][data-draft-key]")
    assert_markdown_input(view, "knowledge-editor", "knowledge-editor-body", body)

    view
    |> form("#knowledge-editor")
    |> render_submit(%{
      body: String.replace(body, "\r\n", "\n") <> " edited",
      frontmatter: "type: Note\ntitle: Edited\n"
    })

    assert {:ok, %{bytes: content}} = Files.download(id, "long.md")
    assert content == String.replace(yaml, "Original", "Edited") <> body <> " edited"
  end

  @tag :external
  test "search has its own totals, page size, OKF tag and type filters", %{conn: conn} do
    id = configure_real_bundle()
    upload_numbered_documents(id, "", 11)
    upload(id, "tagged.md", "---\ntype: Guide\ntags: [linux, os]\n---\nDocument 12")

    upload(
      id,
      "imported.md",
      "---\ntype: Note\nx-gsmlg-labels: [{key: subject, value: linux}]\n---\nDocument 13"
    )

    scan(id)

    {:ok, view, _} =
      live(authenticate(conn), ~p"/gao_knowledge?#{%{bundle: id, path: "tagged.md"}}")

    view |> form("#knowledge-search", search: "Document") |> render_submit()
    assert has_element?(view, "#knowledge-search-total", "13")
    view |> form("#knowledge-search-pagination-size", page_size: "10") |> render_change()

    assert length(Floki.find(Floki.parse_document!(render(view)), ".knowledge-search-results li")) ==
             10

    view |> element("#knowledge-search-pagination .pagination-next") |> render_click()
    assert has_element?(view, ".knowledge-search-results", "tagged.md")
    view |> form("#knowledge-search", search: "", tag: "linux", type: "") |> render_submit()
    assert has_element?(view, "#knowledge-search-total", "2")

    view
    |> form("#knowledge-search", search: "Document", tag: "linux", type: "Guide")
    |> render_submit()

    assert has_element?(view, "#knowledge-search-total", "1")
    refute has_element?(view, ".knowledge-search-results", "imported.md")
    view |> element(".knowledge-search-results a") |> render_click()
    assert has_element?(view, "#knowledge-search-total", "1")
  end

  @tag :external
  @tag timeout: 120_000
  test "the browser can download and resume an attachment larger than 32 MiB", %{conn: conn} do
    id = configure_real_bundle()
    {:ok, bundle} = Bundle.capture(id)
    {:ok, generation} = GSMLG.Storage.EmbeddedESS.generation(bundle.backend)
    bytes = :binary.copy(<<0, 1, 2, 3>>, 8_388_608) <> "tail"

    op =
      GSMLG.Storage.EmbeddedESS.prepare_create(
        bundle.backend,
        generation,
        "files/large.bin",
        bytes,
        "application/octet-stream",
        Ecto.UUID.generate()
      )

    assert {:ok, _} = GSMLG.Storage.EmbeddedESS.commit(bundle.backend, op)
    path = ~p"/gao_knowledge/download?#{%{bundle: id, path: "large.bin"}}"
    conn = authenticate(conn)
    assert conn |> get(path) |> response(200) == bytes
    partial = conn |> put_req_header("range", "bytes=-4") |> get(path)
    assert response(partial, 206) == "tail"
    assert get_resp_header(partial, "content-range") == ["bytes 33554432-33554435/33554436"]
    assert conn |> put_req_header("range", "bytes=33554436-") |> get(path) |> response(416) == ""
  end

  @tag :external
  test "resume requires a matching ETag and empty files have no satisfiable range", %{conn: conn} do
    id = configure_real_bundle()
    upload(id, "resume.txt", "first")
    upload(id, "empty.txt", "")
    path = ~p"/gao_knowledge/download?#{%{bundle: id, path: "resume.txt"}}"
    empty = ~p"/gao_knowledge/download?#{%{bundle: id, path: "empty.txt"}}"
    conn = authenticate(conn)
    [etag] = get_resp_header(get(conn, path), "etag")

    resume = conn |> put_req_header("range", "bytes=1-3") |> put_req_header("if-range", etag)
    assert resume |> get(path) |> response(206) == "irs"
    assert :ok = Files.delete(id, "resume.txt")
    upload(id, "resume.txt", "other")
    full = get(resume, path)
    assert response(full, 200) == "other"
    assert get_resp_header(full, "content-range") == []
    refute get_resp_header(full, "etag") == [etag]
    assert conn |> get(empty) |> response(200) == ""
    invalid = conn |> put_req_header("range", "bytes=0-") |> get(empty)
    assert response(invalid, 416) == ""
    assert get_resp_header(invalid, "content-range") == ["bytes */0"]
  end

  @tag :external
  test "split folder menus create, rename, move and confirm deletion of a subtree", %{conn: conn} do
    id = configure_real_bundle()
    upload(id, "notes/read.md", "note")
    upload(id, "notes/ideas.md", "same stem")
    upload(id, "archive/old.md", "archive")
    {:ok, view, _} = live(authenticate(conn), ~p"/gao_knowledge?#{%{bundle: id, directory: ""}}")

    assert folder_menu_items(view, "") == ["New subdirectory", "Copy full path"]

    assert folder_menu_items(view, "notes") == [
             "New subdirectory",
             "Rename",
             "Move directory",
             "Copy full path",
             "Delete directory"
           ]

    assert has_element?(view, "#knowledge-sidebar [phx-hook=Clipboard][data-clipboard-text='/']")
    assert has_element?(view, "#knowledge-directory a[data-drop-path=notes]", "notes")
    open_folder_action(view, "notes", "create")
    assert has_element?(view, "#knowledge-folder-dialog", "index.md")
    apply_folder_action(view, %{destination: "新 目录"})
    assert_directory_patch(view, directory: "notes/新 目录")
    assert {:ok, %{bytes: ""}} = Files.download(id, "notes/新 目录/index.md")
    assert has_element?(view, "#knowledge-files a", "index.md")

    open_folder_action(view, "notes/新 目录", "rename")
    assert has_element?(view, "#knowledge-folder-form input[value='新 目录']")
    apply_folder_action(view, %{destination: "ideas"})
    assert_directory_patch(view, directory: "notes/ideas")
    assert {:ok, %{bytes: ""}} = Files.download(id, "notes/ideas/index.md")
    assert {:error, :not_found} = Files.download(id, "notes/新 目录/index.md")

    open_folder_action(view, "notes/ideas", "move")
    apply_folder_action(view, %{destination: "/archive/"})
    assert_directory_patch(view, directory: "archive/ideas")
    assert {:ok, %{bytes: ""}} = Files.download(id, "archive/ideas/index.md")
    assert {:ok, %{bytes: "same stem"}} = Files.download(id, "notes/ideas.md")

    open_folder_action(view, "archive/ideas", "delete")
    assert has_element?(view, "#knowledge-folder-dialog", "/archive/ideas")
    assert has_element?(view, "#knowledge-folder-form button.btn-error", "Delete directory")
    view |> element("#knowledge-folder-cancel") |> render_click()
    refute has_element?(view, "#knowledge-folder-dialog")
    assert {:ok, _} = Files.download(id, "archive/ideas/index.md")
    open_folder_action(view, "archive/ideas", "delete")
    apply_folder_action(view, %{})
    assert_directory_patch(view, directory: "archive")
    assert {:error, :not_found} = Files.download(id, "archive/ideas/index.md")
    assert {:ok, %{bytes: "archive"}} = Files.download(id, "archive/old.md")
  end

  @tag :external
  test "a folder action follows an open note and protects the editor",
       %{conn: conn} do
    id = configure_real_bundle()
    upload(id, "docs/nested/a.md", "Read this")
    upload(id, "docs/nested/other/b.md", "Other")
    upload(id, "docs/nested/other/sub/c.md", "Nested")

    {:ok, view, _} =
      live(authenticate(conn), ~p"/gao_knowledge?#{%{bundle: id, path: "docs/nested/a.md"}}")

    open_folder_action(view, "docs", "rename")
    apply_folder_action(view, %{destination: "guides"})
    assert_directory_patch(view, path: "guides/nested/a.md")
    assert has_element?(view, ".knowledge-reading", "Read this")
    assert has_element?(view, "#knowledge-sidebar [data-clipboard-text='/guides/nested/other']")
    open_folder_action(view, "guides/nested/other", "move")
    apply_folder_action(view, %{destination: ""})
    assert {:ok, %{bytes: "Nested"}} = Files.download(id, "other/sub/c.md")
    assert has_element?(view, ".knowledge-reading", "Read this")
    refute has_element?(view, "#knowledge-directory a", "other")

    view |> element("#knowledge-edit") |> render_click()
    assert folder_menu_items(view, "guides") == ["Copy full path"]
    render_click(view, "folder_action", %{path: "guides", action: "delete"})
    refute has_element?(view, "#knowledge-folder-dialog")
    assert_markdown_input(view, "knowledge-editor", "knowledge-editor-body", "Read this")
  end

  @tag :external
  test "folder menus reject unsafe, conflicting, forged and stale changes", %{conn: conn} do
    id = configure_real_bundle()
    upload(id, "notes/one.md", "one")
    upload(id, "notes/sub/two.md", "two")
    upload(id, "elsewhere/data.md", "unlisted")

    {:ok, view, _} =
      live(authenticate(conn), ~p"/gao_knowledge?#{%{bundle: id, directory: "notes"}}")

    for path <- ["", "elsewhere", "notes/one.md", "notes/sub/two.md"] do
      render_click(view, "folder_action", %{path: path, action: "delete"})
      refute has_element?(view, "#knowledge-folder-dialog")
    end

    render_submit(view, "folder_apply", %{path: "notes/sub", action: "delete"})
    assert {:ok, _} = Files.download(id, "notes/sub/two.md")

    open_folder_action(view, "notes", "create")

    for name <- ["../outside", "bad/name", ".hidden", "sub", "one.md"] do
      apply_folder_action(view, %{destination: name})
      assert has_element?(view, "#knowledge-folder-form [role=alert]")
    end

    assert {:error, :not_found} = Files.download(id, "notes/sub/index.md")
    view |> element("#knowledge-folder-cancel") |> render_click()
    open_folder_action(view, "notes", "move")
    apply_folder_action(view, %{destination: "notes/sub"})
    assert has_element?(view, "#knowledge-folder-form [role=alert]")
    view |> element("#knowledge-folder-cancel") |> render_click()

    open_folder_action(view, "notes/sub", "delete")
    upload(id, "notes/sub/arrived.md", "new content")
    assert apply_folder_action(view, %{}) =~ "directory changed"
    refute has_element?(view, "#knowledge-folder-dialog")
    assert {:ok, %{bytes: "new content"}} = Files.download(id, "notes/sub/arrived.md")
    assert {:ok, %{bytes: "two"}} = Files.download(id, "notes/sub/two.md")
    assert {:ok, %{bytes: "one"}} = Files.download(id, "notes/one.md")

    render_patch(view, ~p"/gao_knowledge?#{%{bundle: id, directory: "notes/one.md"}}")
    assert folder_menu_items(view, "notes/one.md") == ["Copy full path"]
    render_click(view, "folder_action", %{path: "notes/one.md", action: "delete"})
    refute has_element?(view, "#knowledge-folder-dialog")
  end

  @tag :external
  test "a read-only library allows copying folder paths but rejects mutations", %{conn: conn} do
    id = configure_real_bundle(writable: false)
    upload(id, "notes/read.md", "read only")
    {:ok, view, _} = live(authenticate(conn), ~p"/gao_knowledge?#{%{bundle: id, directory: ""}}")

    assert has_element?(view, "#knowledge-new-action[disabled]")
    assert has_element?(view, "#knowledge-upload-action[disabled]")
    assert folder_menu_items(view, "") == ["Copy full path"]
    assert folder_menu_items(view, "notes") == ["Copy full path"]
    render_click(view, "folder_action", %{path: "notes", action: "delete"})
    render_submit(view, "folder_apply", %{})
    refute has_element?(view, "#knowledge-folder-dialog")
    assert {:ok, %{bytes: "read only"}} = Files.download(id, "notes/read.md")
  end

  @tag :external
  test "DataGrid selects only the current page and reports partial and full counts in its footer",
       %{conn: conn} do
    id = configure_real_bundle()
    upload_numbered_documents(id, "", 12)
    upload(id, "docs/start.md", "nested")

    {:ok, view, _} =
      live(authenticate(conn), ~p"/gao_knowledge?#{%{bundle: id, directory: "", page_size: 10}}")

    header = "#knowledge-files thead .data-grid-selection-cell input[type=checkbox]"
    rows = "#knowledge-files tbody .data-grid-selection-cell input[type=checkbox]"
    footer = "#knowledge-file-list .data-grid-pagination-summary"

    assert has_element?(view, header <> "[aria-checked=false]")
    refute has_element?(view, ".data-grid-toolbar-actions #knowledge-select-page")
    refute has_element?(view, "#knowledge-selected-count")
    assert_selection_actions(view, [])
    assert has_element?(view, footer, "1–10 of 12")
    view |> element(rows <> "[phx-value-path='entry-01.md']") |> render_click()
    assert has_element?(view, header <> "[aria-checked=mixed]")
    assert has_element?(view, footer <> " #knowledge-selected-count", "1 selected")
    assert has_element?(view, ".data-grid-toolbar-actions #knowledge-move[aria-label=Move]")
    assert_selection_actions(view, ~w(rename move copy delete history clear))

    view |> element(header) |> render_click()
    assert has_element?(view, header <> "[aria-checked=true][checked]")
    assert has_element?(view, footer, "10 selected")
    refute has_element?(view, rows <> ":not([checked])")
    assert_selection_actions(view, ~w(move copy delete clear))

    for button <-
          Floki.find(Floki.parse_document!(render(view)), ".data-grid-toolbar-actions button") do
      assert Floki.text(button) |> String.trim() == ""
      assert Floki.attribute(button, "aria-label") != []
      assert Floki.find(button, "svg") != []
    end

    view |> element(header) |> render_click()
    refute has_element?(view, rows <> "[checked]")
    assert_selection_actions(view, [])
    refute has_element?(view, "#knowledge-selected-count")
    view |> element(header) |> render_click()
    view |> element("#knowledge-directory-pagination .pagination-next") |> render_click()
    assert has_element?(view, header <> "[aria-checked=false]")
    refute has_element?(view, "#knowledge-selected-count")
    view |> element(header) |> render_click()
    assert has_element?(view, footer, "2 selected")
    view |> element("#knowledge-view-files") |> render_click()
    refute has_element?(view, "#knowledge-selected-count")
    assert_selection_actions(view, [])
    view |> element(".knowledge-tile input[phx-value-path='docs']") |> render_click()
    assert_selection_actions(view, ~w(rename move copy delete clear))
    view |> element("[phx-click=finder_clear]") |> render_click()
    assert_selection_actions(view, [])
    view |> element("#knowledge-select-page") |> render_click()
    assert_selection_actions(view, ~w(move copy delete clear))

    assert has_element?(
             view,
             ".knowledge-icon-pagination #knowledge-selected-count",
             "10 selected"
           )

    assert has_element?(view, ".knowledge-tile.is-selected .knowledge-folder-icon")
  end

  @tag :external
  test "DataGrid row actions edit, rename, move and confirm deletion for just that file", %{
    conn: conn
  } do
    id = configure_real_bundle()
    upload(id, "first.md", "# First")
    upload(id, "second.md", "# Second")
    upload(id, "to/keep.md", "# Keep")
    upload(id, "image.png", <<0, 1, 2>>)
    {:ok, view, _} = live(authenticate(conn), ~p"/gao_knowledge?#{%{bundle: id, directory: ""}}")

    action = fn path, op ->
      "#knowledge-files tbody .data-grid-actions-cell button[phx-value-path='#{path}'][phx-value-action='#{op}']"
    end

    assert has_element?(view, "#knowledge-files thead .data-grid-actions-cell", "Actions")
    assert has_element?(view, action.("image.png", "edit") <> "[disabled]")
    render_click(view, "finder_row_action", %{action: "delete", path: "to/keep.md"})
    refute has_element?(view, "#knowledge-file-operation")
    view |> element(action.("first.md", "edit")) |> render_click()
    assert_directory_patch(view, %{path: "first.md"})
    assert_markdown_input(view, "knowledge-editor", "knowledge-editor-body", "# First")
    view |> form("#knowledge-editor") |> render_submit(%{body: "# Revised"})
    assert {:ok, %{bytes: "# Revised"}} = Files.download(id, "first.md")
    view |> element("#knowledge-back-folder") |> render_click()

    view |> element("#knowledge-select-page") |> render_click()
    view |> element(action.("second.md", "rename")) |> render_click()
    assert has_element?(view, "#knowledge-file-operation input[value='second.md']")
    view |> form("#knowledge-file-operation", destination: "renamed.md") |> render_submit()
    render_async(view, 5_000)
    assert {:ok, %{bytes: "# Second"}} = Files.download(id, "renamed.md")
    assert {:error, :not_found} = Files.download(id, "second.md")

    view |> element(action.("renamed.md", "move")) |> render_click()
    view |> form("#knowledge-file-operation", destination: "to") |> render_submit()
    render_async(view, 5_000)
    assert {:ok, %{bytes: "# Second"}} = Files.download(id, "to/renamed.md")

    view |> element("#knowledge-select-page") |> render_click()
    view |> element(action.("first.md", "delete")) |> render_click()
    assert has_element?(view, "#knowledge-file-operation", "first.md")
    assert {:ok, _} = Files.download(id, "first.md")
    view |> element("#knowledge-file-operation [phx-click=finder_cancel]") |> render_click()
    assert has_element?(view, "#knowledge-selected-count", "2 selected")
    assert has_element?(view, "#knowledge-select-page[checked]")
    assert {:ok, _} = Files.download(id, "first.md")
    view |> element(action.("first.md", "delete")) |> render_click()
    view |> form("#knowledge-file-operation") |> render_submit()
    render_async(view, 5_000)
    assert {:error, :not_found} = Files.download(id, "first.md")
    assert {:ok, %{bytes: <<0, 1, 2>>}} = Files.download(id, "image.png")
    assert {:ok, %{bytes: "# Keep"}} = Files.download(id, "to/keep.md")
  end

  @tag :external
  test "Finder selects rows, confirms a drag move, renames and reports stale batches", %{
    conn: conn
  } do
    id = configure_real_bundle()
    upload(id, "one.md", "one")
    upload(id, "two.md", "two")
    upload(id, "docs/start.md", "start")
    {:ok, view, _} = live(authenticate(conn), ~p"/gao_knowledge?#{%{bundle: id, view: "files"}}")
    assert has_element?(view, "#knowledge-finder-actions[phx-hook=KnowledgeFinder]")
    refute has_element?(view, "#knowledge-backup-start")
    view |> element("[phx-click=finder_select][phx-value-path='one.md']") |> render_click()
    view |> element("#knowledge-rename") |> render_click()
    view |> form("#knowledge-file-operation", destination: "new.md") |> render_submit()
    render_async(view, 5_000)
    assert has_element?(view, "#knowledge-files a", "new.md")
    refute has_element?(view, "#knowledge-files a", "one.md")

    for path <- ["new.md", "two.md"] do
      view |> element("[phx-click=finder_select][phx-value-path='#{path}']") |> render_click()
    end

    render_hook(view, "finder_drop", %{source: "two.md", destination: "docs"})
    assert has_element?(view, "#knowledge-file-operation input[value='docs']")
    assert {:ok, %{bytes: "two"}} = Files.download(id, "two.md")
    view |> form("#knowledge-file-operation") |> render_submit()
    render_async(view, 5_000)
    assert {:ok, %{bytes: "one"}} = Files.download(id, "docs/new.md")
    assert {:ok, %{bytes: "two"}} = Files.download(id, "docs/two.md")
    view |> element("[phx-click=finder_select][phx-value-path='docs']") |> render_click()
    view |> element("#knowledge-delete") |> render_click()
    upload(id, "docs/unseen.md", "remain")
    view |> form("#knowledge-file-operation") |> render_submit()
    assert render_async(view, 5_000) =~ "directory changed"
    assert {:ok, %{bytes: "remain"}} = Files.download(id, "docs/unseen.md")
    assert {:ok, %{bytes: "one"}} = Files.download(id, "docs/new.md")
  end

  @tag :external
  test "Finder explicitly enables versioning and restores a retained version", %{conn: conn} do
    id = configure_real_bundle()
    upload(id, "one.md", "before")
    {:ok, view, _} = live(authenticate(conn), ~p"/gao_knowledge?#{%{bundle: id, view: "files"}}")
    view |> element("[phx-click=finder_select]") |> render_click()
    view |> element("#knowledge-history") |> render_click()
    view |> element("#knowledge-history-enable[data-confirm]") |> render_click()
    refute has_element?(view, "#knowledge-history-enable")
    actor = %{id: "writer"}
    assert {:ok, %{revision: token}} = GSMLG.GaoKnowledge.read_document(actor, id, "one.md")
    assert {:ok, _} = GSMLG.GaoKnowledge.save_document(actor, id, "one.md", token, "after")
    render_click(view, "refresh")
    view |> element("[phx-click=finder_select]") |> render_click()
    view |> element("#knowledge-history") |> render_click()

    view
    |> element("#knowledge-versions [phx-click=finder_restore][data-confirm]")
    |> render_click()

    render_async(view, 5_000)
    assert {:ok, %{bytes: "before"}} = Files.download(id, "one.md")
  end

  @tag :external
  test "file toolbars own creation and upload and settings returns to the same location", %{
    conn: conn
  } do
    id = configure_real_bundle()
    configure_bundles(Map.put(Bundle.settings(), :backup_bucket, ""))
    upload(id, "docs/guide.md", "Guide")
    conn = authenticate(conn)

    for view_params <- [%{}, %{view: "files"}] do
      params = Map.merge(%{bundle: id, directory: "docs", page_size: 25}, view_params)
      {:ok, view, _} = live(conn, ~p"/gao_knowledge?#{params}")

      refute has_element?(
               view,
               ".knowledge-mast #knowledge-new-action, .knowledge-mast #knowledge-upload-action"
             )

      refute has_element?(view, "#knowledge-backups, #knowledge-backup-panel, [phx-click=backup]")

      for action <- ~w(new upload) do
        assert has_element?(
                 view,
                 ".data-grid-toolbar-actions #knowledge-#{action}-action:not([disabled]) svg"
               )
      end

      assert has_element?(
               view,
               ".knowledge-mast #knowledge-settings[href^='/gao_knowledge/settings']"
             )

      {:ok, settings, _} =
        view |> element("#knowledge-settings") |> render_click() |> follow_redirect(conn)

      assert has_element?(settings, "#knowledge-backup-panel", "S3 backup")
      assert has_element?(settings, "#knowledge-backup-panel", id)
      assert has_element?(settings, "#knowledge-backup-panel", "backup_bucket")
      assert has_element?(settings, "#knowledge-backup-start[disabled]")
      assert has_element?(settings, "#knowledge-backup-verify[disabled]")
      refute has_element?(settings, "#knowledge-browser")
      render_click(settings, "backup", %{action: "export"})
      assert %{state: :idle} = GSMLG.GaoKnowledge.Backup.Job.status(id)

      {:ok, back, _} =
        settings |> element("#knowledge-settings-back") |> render_click() |> follow_redirect(conn)

      assert has_element?(back, "#knowledge-files a", "guide.md")

      assert has_element?(
               back,
               "#knowledge-directory-pagination-size option[value='25'][selected]"
             )

      assert has_element?(
               back,
               if(view_params == %{}, do: "#knowledge-file-list", else: "#knowledge-finder")
             )
    end
  end

  @tag :external
  test "settings runs an explicitly configured S3 backup independently of the browser", %{
    conn: conn
  } do
    alias ExStorageService.IAM
    alias GSMLG.GaoKnowledge.Backup.Job

    id = configure_real_bundle()
    upload(id, "index.md", "backup test")
    settings = Bundle.settings()
    bucket = "backup-" <> Ecto.UUID.generate()
    :ok = ExStorageService.Metadata.create_bucket(bucket)
    {:ok, %{id: user}} = IAM.User.create_user(bucket)
    {:ok, %{id: policy}} = IAM.Policy.create_policy(bucket, IAM.Policy.full_access_statements())
    :ok = IAM.Policy.attach_policy(user, policy)
    {:ok, key} = IAM.AccessKey.create_access_key(user)

    for {name, value} <- [
          {"GAO_KNOWLEDGE_BACKUP_ACCESS_KEY_ID", key.access_key_id},
          {"GAO_KNOWLEDGE_BACKUP_SECRET_ACCESS_KEY", key.secret_access_key},
          {"GAO_KNOWLEDGE_BACKUP_SESSION_TOKEN", nil}
        ] do
      previous = System.get_env(name)

      on_exit(fn ->
        if previous, do: System.put_env(name, previous), else: System.delete_env(name)
      end)

      if value, do: System.put_env(name, value), else: System.delete_env(name)
    end

    configure_bundles(
      Map.merge(settings, %{
        backup_bucket: bucket,
        backup_prefix: "private",
        backup_region: "us-east-1",
        backup_endpoint: "http://127.0.0.1:#{settings.listener_port}"
      })
    )

    conn = authenticate(conn)
    url = ~p"/gao_knowledge?#{%{bundle: id, view: "files"}}"
    {:ok, view, _} = live(conn, url)
    refute has_element?(view, "#knowledge-backups, #knowledge-backup-panel")
    render_click(view, "backup", %{action: "export"})
    assert %{state: :idle} = Job.status(id)

    {:ok, settings_view, _} =
      view |> element("#knowledge-settings") |> render_click() |> follow_redirect(conn)

    assert has_element?(settings_view, "#knowledge-backup-panel", "s3://#{bucket}/private")
    settings_view |> element("#knowledge-backup-start") |> render_click()
    GenServer.stop(settings_view.pid)
    assert %{state: :completed, report: %{id: manifest, files: 1}} = await_backup(id)
    {:ok, next, _} = live(conn, ~p"/gao_knowledge/settings?#{%{bundle: id}}")
    assert has_element?(next, "#knowledge-backup-id", manifest)
    next |> element("#knowledge-backup-verify") |> render_click()
    assert %{state: :verified, report: %{id: ^manifest}} = await_backup(id)
    assert has_element?(next, "#knowledge-backup-status", "Verified")
    assert {:ok, [^manifest]} = GSMLG.GaoKnowledge.Operator.run(["backup-list"])
    refute render(next) =~ key.secret_access_key
    refute render(next) =~ key.access_key_id
    assert %{state: :idle} = Job.status("another-bundle")
  end

  defp await_backup(id) do
    Enum.reduce_while(1..500, nil, fn _, _ ->
      case GSMLG.GaoKnowledge.Backup.Job.status(id) do
        %{state: :running} ->
          Process.sleep(20)
          {:cont, nil}

        result ->
          {:halt, result}
      end
    end)
  end

  defp configure_real_bundle(opts \\ []) do
    assert %{enabled: true} = settings = Bundle.settings()
    :ok = :sys.suspend(Reconciler)
    on_exit(fn -> :sys.resume(Reconciler) end)
    id = "admin-test-#{Ecto.UUID.generate()}"
    :ok = ExStorageService.Metadata.create_bucket(id)

    if Keyword.get(opts, :writable, true) do
      assert :ok =
               ExStorageService.Metadata.FilesystemNamespace.enable(id, directories: ["files"])
    end

    configure_bundles(Map.put(settings, :bundles, [%{id: id, bucket: id, prefix: "files/"}]))
    id
  end

  defp upload(id, path, bytes) do
    assert {:ok, _} = Files.upload(id, path, bytes, MIME.from_path(path))
  end

  defp upload_numbered_documents(id, prefix, count) do
    for number <- 1..count do
      name = "entry-" <> String.pad_leading(Integer.to_string(number), 2, "0") <> ".md"
      upload(id, prefix <> name, "Document #{number}")
    end
  end

  defp upload_folders(id, count) do
    for n <- 1..count do
      name = "folder-" <> String.pad_leading(Integer.to_string(n), 2, "0")
      upload(id, name <> "/file.md", "File")
    end
  end

  defp folder_menu_items(view, path) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("#knowledge-sidebar [data-folder-path='/#{path}'] [role=menuitem]")
    |> Enum.map(&String.trim(Floki.text(&1)))
  end

  defp open_folder_action(view, path, action) do
    view
    |> element("#knowledge-sidebar [data-folder-path='/#{path}'] [phx-value-action='#{action}']")
    |> render_click()

    assert has_element?(view, "#knowledge-folder-form")
  end

  defp apply_folder_action(view, params) do
    view |> form("#knowledge-folder-form", params) |> render_submit()
    render_async(view, 5_000)
  end

  defp assert_selection_actions(view, enabled) do
    for {action, icon} <- [
          {"rename", "ui:rename"},
          {"move", "ui:file-move"},
          {"copy", "ui:copy"},
          {"delete", "ui:trash"},
          {"history", "ui:history"},
          {"clear", "ui:close"}
        ] do
      button = if action == "clear", do: "[phx-click=finder_clear]", else: "#knowledge-" <> action
      state = if action in enabled, do: ":not([disabled])", else: "[disabled]"

      assert has_element?(
               view,
               ".data-grid-toolbar-actions " <>
                 button <> state <> " svg[data-icon='#{icon}']:not([data-icon-missing])"
             )
    end
  end

  defp directory_entry_count(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("#knowledge-directory li")
    |> length()
  end

  defp assert_directory_range(view, first, last, total) do
    assert has_element?(view, "#knowledge-entry-range", "#{first}–#{last} of #{total}")
  end

  defp assert_directory_patch(view, expected) do
    query = view |> assert_patch() |> URI.parse() |> Map.fetch!(:query)
    params = Map.merge(%{"page" => "1", "page_size" => "50"}, URI.decode_query(query || ""))

    for {key, value} <- expected, do: assert(params[to_string(key)] == value)
  end

  defp assert_yaml_input(view, form_id, yaml) do
    selector =
      "##{form_id} el-dm-code-engine[name=frontmatter][language=yaml][theme=duskmoon][wrap]"

    assert has_element?(view, selector)
    refute has_element?(view, "##{form_id} textarea[name=frontmatter]")

    [value] =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.find(selector)
      |> Floki.attribute("value")

    assert String.replace(value, "\r\n", "\n") == String.replace(yaml, "\r\n", "\n")
  end

  defp draft_form_key(view, form_id) do
    [key] =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.find("##{form_id}")
      |> Floki.attribute("data-draft-key")

    key
  end

  defp assert_yaml_block(view, yaml) do
    selector =
      "#knowledge-frontmatter[phx-hook=KnowledgeYaml] el-dm-code-block[language=yaml] pre code.language-yaml"

    assert has_element?(view, selector)
    text = view |> render() |> Floki.parse_document!() |> Floki.find(selector) |> Floki.text()
    assert String.replace(text, "\r\n", "\n") == String.replace(yaml, "\r\n", "\n")
  end

  defp assert_markdown_input(view, form_id, input_id, body) do
    selector =
      "##{form_id} el-dm-markdown-input##{input_id}[name=body][phx-hook=FormElementHook]"

    assert has_element?(view, selector)

    values =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.find(selector)
      |> Floki.attribute("value")

    assert Enum.map(values, &String.replace(&1, "\r\n", "\n")) ==
             [String.replace(body, "\r\n", "\n")]
  end

  defp scan(id) do
    assert {:ok, _} = Reconciler.step(id, force: true)

    assert Enum.reduce_while(1..50, nil, fn _, _ ->
             case Reconciler.step(id) do
               {:ok, :idle} -> {:halt, :done}
               {:ok, :more} -> {:cont, nil}
             end
           end) == :done
  end

  defp configure_bundles(settings) do
    previous = Bundle.settings()
    Application.put_env(:gsmlg_gao_knowledge, :settings, settings)
    on_exit(fn -> Application.put_env(:gsmlg_gao_knowledge, :settings, previous) end)
  end

  defp authenticate(conn) do
    conn
    |> with_secret_key_base()
    |> Plug.Test.init_test_session(%{})
    |> Guardian.Plug.sign_in(AdminGuardian, user_fixture(), %{}, token_type: "access")
  end

  defp with_secret_key_base(conn), do: %{conn | secret_key_base: @secret_key_base}
end
