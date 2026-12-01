defmodule GSMLG.AdminWeb.GaoKnowledgeLiveTest do
  use GSMLG.AdminWeb.ConnCase, async: false

  import GSMLG.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GSMLG.AdminWeb.Guardian, as: AdminGuardian
  alias GSMLG.GaoKnowledge.{Bundle, Files, Projections, Reconciler}

  @secret_key_base String.duplicate("a", 64)

  test "the file browser and downloads require an admin session", %{conn: conn} do
    conn = with_secret_key_base(conn)

    assert {:error, {:redirect, %{to: "/sign_in"}}} = live(conn, "/gao_knowledge")

    assert conn
           |> get("/gao_knowledge/download", %{"bundle" => "manual", "path" => "index.md"})
           |> redirected_to() == "/sign_in"
  end

  test "an empty installation shows setup and legacy status", %{conn: conn} do
    configure_bundles(%{enabled: false, bundles: []})

    {:ok, view, _html} = conn |> authenticate() |> live("/gao_knowledge")

    assert has_element?(view, "h1", "Gao Knowledge")
    assert has_element?(view, "#knowledge-migration", "Legacy notes are active")
    assert has_element?(view, "#knowledge-bundles-empty", "No knowledge bundles configured")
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

    assert has_element?(view, "#knowledge-file h2", path)
    assert has_element?(view, "#knowledge-file", "Current in local search")
    assert has_element?(view, "#knowledge-supporting-files", "diagram.png")
    assert has_element?(view, "#knowledge-references", "missing.svg")
    refute has_element?(view, "#knowledge-references", "diagram.png")
    assert has_element?(view, "#knowledge-references", "broken_link")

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

    file =
      file_input(view, "#knowledge-upload", :file, [
        %{last_modified: 0, name: "manual.txt", content: "upload bytes", type: "text/plain"}
      ])

    assert render_upload(file, "manual.txt") =~ "100%"
    assert view |> form("#knowledge-upload") |> render_submit() =~ "File uploaded."
    assert {:ok, %{bytes: "upload bytes"}} = Files.download(id, "projects/manual.txt")

    assert view
           |> form("#knowledge-copy", %{destination: "projects/copy.md"})
           |> render_submit() =~ "File copied."

    assert {:ok, %{bytes: ^expected}} = Files.download(id, "projects/copy.md")

    view |> element(~s(button[phx-click="delete"])) |> render_click()
    assert_patch(view, ~p"/gao_knowledge?#{%{bundle: id, directory: "projects"}}")
    assert {:error, :not_found} = Files.download(id, path)
    assert {:ok, %{bytes: <<0, 1, 2>>}} = Files.download(id, directory <> "/diagram.png")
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
    {:ok, view, _html} = live(conn, ~p"/gao_knowledge?#{%{bundle: id, path: "index.md"}}")
    assert has_element?(view, "#knowledge-supporting-files", "index/")
    assert has_element?(view, "#knowledge-supporting-files", "image.png")
    refute has_element?(view, "#knowledge-references", "broken_link")

    view |> element(~s(button[phx-click="delete"])) |> render_click()
    assert {:error, :not_found} = Files.download(id, "index.md")
    assert {:ok, %{bytes: <<0, 1, 2>>}} = Files.download(id, "index/image.png")
    scan(id)

    assert [%{"kind" => "file", "target_path" => "index/image.png"}] =
             Projections.links(Projections.file(id, "other.md"))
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
