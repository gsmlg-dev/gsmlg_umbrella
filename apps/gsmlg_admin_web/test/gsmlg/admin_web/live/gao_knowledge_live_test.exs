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

    assert conn
           |> get("/gao_knowledge/download", %{"bundle" => "manual", "path" => "index.md"})
           |> redirected_to() == "/sign_in"
  end

  test "an empty installation shows setup without retired note state", %{conn: conn} do
    configure_bundles(%{enabled: false, bundles: []})

    {:ok, view, _html} = conn |> authenticate() |> live("/gao_knowledge")

    assert has_element?(view, "h1", "Gao Knowledge")
    refute has_element?(view, "#knowledge-migration")
    assert has_element?(view, "#knowledge-bundles-empty", "Connect a knowledge library")
    refute has_element?(view, "#knowledge-upload")
  end

  test "an authenticated download rejects an unknown bundle", %{conn: conn} do
    assert conn
           |> authenticate()
           |> get("/gao_knowledge/download", %{"bundle" => "unknown", "path" => "index.md"})
           |> response(404) == "File not found"
  end

  @tag :external
  test "browses and manages real bundle files with revision-checked edits", %{conn: conn} do
    assert %{enabled: true} = settings = Bundle.settings()

    :ok = :sys.suspend(Reconciler)
    on_exit(fn -> :sys.resume(Reconciler) end)

    id = "admin-test-#{Ecto.UUID.generate()}"
    :ok = ExStorageService.Metadata.create_bucket(id)
    assert :ok = ExStorageService.Metadata.FilesystemNamespace.enable(id, directories: ["files"])
    configure_bundles(Map.put(settings, :bundles, [%{id: id, bucket: id, prefix: "files/"}]))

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
    assert has_element?(view, "#knowledge-supporting-files", "diagram.png")
    assert has_element?(view, "#knowledge-references", "missing.svg")
    refute has_element?(view, "#knowledge-references", "diagram.png")
    assert has_element?(view, "#knowledge-references", "broken_link")
    refute has_element?(view, "#knowledge-copy")
    refute has_element?(view, ~s(button[phx-click="delete"]))
    refute has_element?(view, "summary", "Copy or delete file")

    result =
      view
      |> form("#knowledge-replace", %{old_text: "Original", new_text: "Replacement"})
      |> render_submit()

    assert result =~ "Edit saved."
    assert has_element?(view, "#knowledge-file", "Projection is behind the current revision")

    conflict =
      other
      |> form("#knowledge-replace", %{old_text: "Original", new_text: "Stale edit"})
      |> render_submit()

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

    view |> element("#knowledge-upload-action") |> render_click()

    file =
      file_input(view, "#knowledge-upload", :file, [
        %{last_modified: 0, name: "manual.txt", content: "upload bytes", type: "text/plain"}
      ])

    assert render_upload(file, "manual.txt") =~ "100%"
    assert view |> form("#knowledge-upload") |> render_submit() =~ "File uploaded."
    assert {:ok, %{bytes: "upload bytes"}} = Files.download(id, "projects/manual.txt")

    render_click(view, "read")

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

    assert has_element?(view, "#knowledge-directory", "This folder is empty.")
    refute has_element?(view, "#knowledge-page-size-form")
    refute has_element?(view, "#knowledge-directory-pagination")
    assert has_element?(view, "#knowledge-browser-toggle[aria-expanded=false]")
    view |> element("#knowledge-browser-toggle") |> render_click()
    assert has_element?(view, "#knowledge-sidebar[data-open=true]")
    body = "# Meeting log\n\n[Agenda](agenda.md)"

    assert has_element?(
             view,
             "#knowledge-create textarea[name=frontmatter][placeholder='type: Note']"
           )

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

    view |> element("#knowledge-new-action") |> render_click()

    assert view
           |> form("#knowledge-create", filename: "meeting.md")
           |> render_submit(%{frontmatter: "type: Note", body: "Duplicate"}) =~ "already exists"

    assert {:ok, %{bytes: ^expected}} = Files.download(id, "meeting.md")
  end

  @tag :external
  test "switches between the OKF document and filesystem views", %{conn: conn} do
    id = configure_real_bundle()
    filename = "one % 中.md"
    path = "docs/" <> filename
    source = "---\ntype: Note\ntitle: Concept title\n---\n# Example body\n"
    image = <<0, 1, 2>>

    upload(id, "index.md", "# Library index\n")
    upload(id, path, source)
    upload(id, "docs/one % 中/diagram.png", image)
    scan(id)

    conn = authenticate(conn)
    {:ok, view, _} = live(conn, ~p"/gao_knowledge?#{%{bundle: id}}")

    assert has_element?(view, "#knowledge-file .markdown-body h1", "Library index")
    view |> element("#knowledge-view-files") |> render_click()
    assert_directory_patch(view, %{view: "files"})
    assert has_element?(view, "#knowledge-finder a", "index.md")
    refute has_element?(view, "#knowledge-file")
    refute has_element?(view, "#knowledge-create")

    view |> element("#knowledge-finder a", "docs") |> render_click()
    assert_directory_patch(view, %{view: "files", directory: "docs"})
    assert has_element?(view, "#knowledge-finder a", filename)
    refute has_element?(view, "#knowledge-finder a", "Concept title")

    view |> element("#knowledge-finder a", filename) |> render_click()
    assert_directory_patch(view, %{view: nil, path: path})
    assert has_element?(view, "#knowledge-file h2", "Concept title")
    assert has_element?(view, "#knowledge-file .markdown-body h1", "Example body")
    refute has_element?(view, "#knowledge-finder")

    download_url = ~p"/gao_knowledge/download?#{%{bundle: id, path: path}}"
    assert has_element?(view, "#knowledge-file a[href='#{download_url}']", "Download")
    assert conn |> get(download_url) |> response(200) == source

    view |> element("#knowledge-view-files") |> render_click()
    assert_directory_patch(view, %{view: "files"})
    assert has_element?(view, "#knowledge-finder a", filename)

    attachment_directory = "docs/one % 中"

    attachment_directory_url =
      ~p"/gao_knowledge?#{%{bundle: id, directory: attachment_directory, view: "files"}}"

    view
    |> element("#knowledge-finder a[href='#{attachment_directory_url}']")
    |> render_click()

    assert_directory_patch(view, %{view: "files", directory: attachment_directory})
    assert has_element?(view, "#knowledge-finder a", "diagram.png")

    image_url =
      ~p"/gao_knowledge/download?#{%{bundle: id, path: attachment_directory <> "/diagram.png"}}"

    assert conn |> get(image_url) |> response(200) == image

    view |> element("#knowledge-finder nav a", "Root") |> render_click()
    assert_directory_patch(view, %{view: "files", directory: ""})
    assert has_element?(view, "#knowledge-finder a", "index.md")

    view |> element("#knowledge-view-documents") |> render_click()
    assert_directory_patch(view, %{view: nil})
    assert has_element?(view, "#knowledge-directory")
    refute has_element?(view, "#knowledge-finder")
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

    assert has_element?(view, "#knowledge-finder.table-compact .data-grid-viewport[tabindex='0']")
    view |> element("#knowledge-finder-density[aria-pressed='true']") |> render_click()
    assert has_element?(view, "#knowledge-finder-density[aria-pressed='false']")
    refute has_element?(view, "#knowledge-finder.table-compact")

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
    assert has_element?(view, "#knowledge-finder-density[aria-pressed='false']")
    assert has_element?(view, "#knowledge-finder a", "entry-11.md")
    assert has_element?(view, "#knowledge-finder a", "entry-12.md")
    refute has_element?(view, "#knowledge-finder a", "entry-10.md")
  end

  @tag :external
  test "paginates real sidebar entries with an adjustable visible page size", %{conn: conn} do
    id = configure_real_bundle()
    upload_numbered_documents(id, "", 26)
    scan(id)
    {:ok, view, _} = conn |> authenticate() |> live(~p"/gao_knowledge?#{%{bundle: id}}")

    assert has_element?(view, "#knowledge-page-size-form label")
    assert has_element?(view, "#knowledge-page-size-form[phx-change=change_directory_page_size]")

    assert has_element?(
             view,
             "#knowledge-page-size-form select[name=page_size] option[value='50'][selected]"
           )

    assert view
           |> render()
           |> Floki.parse_document!()
           |> Floki.find("#knowledge-page-size-form select[name=page_size] option")
           |> Floki.attribute("value") == ["10", "25", "50", "100", "200"]

    assert directory_entry_count(view) == 26
    assert_directory_range(view, 1, 26, 26)
    refute has_element?(view, "#knowledge-directory-pagination")
    refute has_element?(view, "#knowledge-sidebar #knowledge-index")

    view |> form("#knowledge-page-size-form", page_size: "10") |> render_change()
    assert_directory_patch(view, %{page: "1", page_size: "10"})
    assert directory_entry_count(view) == 10
    assert has_element?(view, "#knowledge-directory", "entry-01.md")
    assert has_element?(view, "#knowledge-directory", "entry-10.md")
    refute has_element?(view, "#knowledge-directory", "entry-11.md")
    assert_directory_range(view, 1, 10, 26)

    assert has_element?(
             view,
             "#knowledge-directory-pagination.pagination .pagination-prev[disabled]"
           )

    view
    |> element(
      "#knowledge-directory-pagination .pagination-next[phx-click=change_directory_page][phx-value-current='2']"
    )
    |> render_click()

    assert_directory_patch(view, %{page: "2", page_size: "10"})
    assert directory_entry_count(view) == 10
    refute has_element?(view, "#knowledge-directory", "entry-10.md")
    assert has_element?(view, "#knowledge-directory", "entry-11.md")
    assert has_element?(view, "#knowledge-directory", "entry-20.md")
    refute has_element?(view, "#knowledge-directory", "entry-21.md")
    assert_directory_range(view, 11, 20, 26)

    view |> element("#knowledge-directory-pagination .pagination-next") |> render_click()
    assert_directory_patch(view, %{page: "3", page_size: "10"})
    assert directory_entry_count(view) == 6
    assert_directory_range(view, 21, 26, 26)
    assert has_element?(view, "#knowledge-directory-pagination .pagination-next[disabled]")

    view |> form("#knowledge-page-size-form", page_size: "50") |> render_change()
    assert_directory_patch(view, %{page: "1", page_size: "50"})
    assert directory_entry_count(view) == 26
    assert_directory_range(view, 1, 26, 26)
    refute has_element?(view, "#knowledge-directory-pagination")
  end

  @tag :external
  test "opens a directory page from its URL and retains page size across folders", %{conn: conn} do
    id = configure_real_bundle()
    upload_numbered_documents(id, "docs/", 12)
    scan(id)

    url = ~p"/gao_knowledge?#{%{bundle: id, directory: "docs", page: 2, page_size: 10}}"
    {:ok, view, _} = conn |> authenticate() |> live(url)

    assert directory_entry_count(view) == 2
    assert has_element?(view, "#knowledge-directory", "entry-11.md")
    assert has_element?(view, "#knowledge-directory", "entry-12.md")
    refute has_element?(view, "#knowledge-directory", "entry-01.md")
    assert_directory_range(view, 11, 12, 12)
    assert has_element?(view, "#knowledge-page-size-form option[value='10'][selected]")

    view |> element("#knowledge-sidebar nav a", "Root") |> render_click()
    assert_directory_patch(view, %{directory: "", page: "1", page_size: "10"})
    assert has_element?(view, "#knowledge-directory", "docs/")
    refute has_element?(view, "#knowledge-directory-pagination")

    view |> element("#knowledge-directory a", "docs/") |> render_click()
    assert_directory_patch(view, %{directory: "docs", page: "1", page_size: "10"})
    assert directory_entry_count(view) == 10
    assert has_element?(view, "#knowledge-directory", "entry-01.md")
    refute has_element?(view, "#knowledge-directory", "entry-11.md")
    assert_directory_range(view, 1, 10, 12)
  end

  @tag :external
  test "sidebar pagination preserves the open document, stale draft and expanded mobile browser",
       %{
         conn: conn
       } do
    id = configure_real_bundle()
    upload_numbered_documents(id, "", 26)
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
    view |> element("#knowledge-directory-pagination .pagination-next") |> render_click()
    assert_directory_patch(view, %{path: path, page: "2", page_size: "10"})
    assert has_element?(view, ".knowledge-file-path", path)
    assert_markdown_input(view, "knowledge-editor", "knowledge-editor-body", draft)
    assert has_element?(view, "#knowledge-editor textarea[name=frontmatter]", "x-draft: keep me")
    assert has_element?(view, "#knowledge-sidebar[data-open=true]")
    assert has_element?(view, "#knowledge-browser-toggle[aria-expanded=true]")

    view |> form("#knowledge-page-size-form", page_size: "25") |> render_change()
    assert_directory_patch(view, %{path: path, page: "1", page_size: "25"})
    assert has_element?(view, ".knowledge-file-path", path)
    assert_markdown_input(view, "knowledge-editor", "knowledge-editor-body", draft)
    assert has_element?(view, "#knowledge-editor textarea[name=frontmatter]", "x-draft: keep me")
    assert has_element?(view, "#knowledge-sidebar[data-open=true]")
    assert {:ok, %{bytes: "Saved elsewhere"}} = Files.download(id, path)
  end

  @tag :external
  test "edits YAML separately from Markdown while preserving authored fields and CRLF bytes", %{
    conn: conn
  } do
    id = configure_real_bundle()

    yaml =
      "type: Note\r\ntitle: \"Authored title\"\r\nx-extra:\r\n  owner: \"Ada\"\r\n# author comment\r\n"

    source = "---\r\n" <> yaml <> "---\r\nOriginal\r\n"
    upload(id, "authored.md", source)
    scan(id)

    {:ok, view, _} =
      conn |> authenticate() |> live(~p"/gao_knowledge?#{%{bundle: id, path: "authored.md"}}")

    view |> element("#knowledge-edit") |> render_click()
    assert has_element?(view, "#knowledge-editor textarea[name=frontmatter]", "x-extra:")
    assert has_element?(view, "#knowledge-editor textarea[name=frontmatter]", "# author comment")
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
  end

  @tag :external
  test "invalid YAML preserves the draft and cannot create or replace stored bytes", %{conn: conn} do
    id = configure_real_bundle()
    conn = authenticate(conn)
    {:ok, view, _} = live(conn, ~p"/gao_knowledge?#{%{bundle: id}}")
    invalid_yaml = "type: [unterminated"

    view
    |> form("#knowledge-create", filename: "invalid")
    |> render_submit(%{frontmatter: invalid_yaml, body: "Unsaved new document"})

    assert {:error, :not_found} = Files.download(id, "invalid.md")
    assert has_element?(view, "#knowledge-create textarea[name=frontmatter]", invalid_yaml)
    assert_markdown_input(view, "knowledge-create", "knowledge-draft", "Unsaved new document")

    upload(id, "existing.md", "Existing bytes")
    scan(id)
    render_patch(view, ~p"/gao_knowledge?#{%{bundle: id, path: "existing.md"}}")
    view |> element("#knowledge-edit") |> render_click()

    view
    |> form("#knowledge-editor")
    |> render_submit(%{frontmatter: invalid_yaml, body: "Unsaved edit"})

    assert {:ok, %{bytes: "Existing bytes"}} = Files.download(id, "existing.md")
    assert has_element?(view, "#knowledge-editor textarea[name=frontmatter]", invalid_yaml)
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

    for label <- ["docs", "docs/", "/docs"] do
      assert has_element?(view, "#knowledge-references a[href='#{directory_url}']", label)
    end

    view |> element("#knowledge-references a", "docs/") |> render_click()
    assert_patch(view, directory_url)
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
  test "reserved Markdown shows its stem directory and deletion preserves shared files", %{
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
    assert has_element?(view, "#knowledge-supporting-files", "index/")
    assert has_element?(view, "#knowledge-supporting-files", "image.png")
    refute has_element?(view, "#knowledge-references", "broken_link")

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

  defp configure_real_bundle do
    assert %{enabled: true} = settings = Bundle.settings()
    :ok = :sys.suspend(Reconciler)
    on_exit(fn -> :sys.resume(Reconciler) end)
    id = "admin-test-#{Ecto.UUID.generate()}"
    :ok = ExStorageService.Metadata.create_bucket(id)
    assert :ok = ExStorageService.Metadata.FilesystemNamespace.enable(id, directories: ["files"])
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
