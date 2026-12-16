defmodule GSMLG.GaoKnowledge.DocumentSourceTest do
  use ExUnit.Case, async: true

  alias GSMLG.GaoKnowledge.{DocumentSource, Okf}

  test "fields retains the authored YAML and Markdown bytes" do
    yaml = "type: Custom # keep\r\nx-peer: {nested: [yes, 42]}\r\n"
    body = "# 文档\r\n\r\nBody\r\n"

    assert DocumentSource.fields("docs/example.md", "---\r\n" <> yaml <> "---\r\n" <> body) ==
             %{frontmatter: yaml, body: body, split?: true}
  end

  test "ordinary Markdown starts with empty author fields while reserved files stay raw" do
    assert DocumentSource.fields("note.md", "# Body\n") ==
             %{frontmatter: "", body: "# Body\n", split?: true}

    for path <- ["file.txt", "LICENSE", "log.md", "docs/log.md", "docs/index.md"] do
      raw = "---\nA literal text file\n"
      assert DocumentSource.fields(path, raw) == %{frontmatter: "", body: raw, split?: false}
    end

    assert %{split?: true, frontmatter: ""} = DocumentSource.fields("index.md", "# Bundle\n")
  end

  test "malformed and unsupported source is exposed in full for repair" do
    for raw <- [
          "---\ntype: Note\nmissing delimiter",
          "---\n[list]\n---\nBody",
          "---\nx: one\nx: two\n---\nBody",
          <<255>>
        ] do
      assert DocumentSource.fields("note.md", raw) ==
               %{frontmatter: "", body: raw, split?: false}
    end
  end

  test "create defaults only missing ordinary document metadata" do
    assert {:ok, raw} = DocumentSource.create("docs/设计.v2.md", "", "# Body\n")

    assert %{frontmatter: %{"type" => "Note", "title" => "设计.v2"}, body: "# Body\n"} =
             Okf.parse("docs/设计.v2.md", raw)

    assert {:ok, quoted} = DocumentSource.create("a\"b: c.md", "", "Body")
    assert %{frontmatter: %{"title" => "a\"b: c"}} = Okf.parse("a\"b: c.md", quoted)
  end

  test "create preserves custom types, explicit nulls, unknown values and comments" do
    yaml =
      "# authored\ntype: Novel Type\ntitle: null\nx-peer: &peer {nested: [yes, 42]}\nx-alias: *peer\n"

    assert {:ok, raw} = DocumentSource.create("custom.md", yaml, "Body")
    assert raw == "---\n" <> yaml <> "---\nBody"

    assert %{
             frontmatter: %{
               "type" => "Novel Type",
               "title" => nil,
               "x-peer" => peer,
               "x-alias" => peer
             }
           } = Okf.parse("custom.md", raw)

    assert peer == %{"nested" => ["yes", 42]}
  end

  test "create supports flow mapping metadata when adding missing defaults" do
    assert {:ok, raw} = DocumentSource.create("flow.md", "{type: Custom, x-peer: [1, 2]}", "Body")

    assert %{frontmatter: %{"type" => "Custom", "title" => "flow", "x-peer" => [1, 2]}} =
             Okf.parse("flow.md", raw)
  end

  test "create never injects author metadata into reserved or non-Markdown files" do
    for path <- ["log.md", "docs/log.md", "docs/index.md", "plain.txt"] do
      assert {:ok, "Body\r\n"} = DocumentSource.create(path, "", "Body\r\n")
      assert {:error, :invalid_frontmatter} = DocumentSource.create(path, "type: Note", "Body")
    end

    yaml = "okf_version: '0.3'\ntitle: Library\nx-bundle: true\n"
    assert {:ok, raw} = DocumentSource.create("index.md", yaml, "# Library")
    assert raw == "---\n" <> yaml <> "---\n# Library"
  end

  test "invalid YAML mappings cannot be created or saved" do
    for yaml <- ["[list]", "x: [broken", "x: one\nx: two", "x: one\n---\nignored: true"] do
      assert {:error, :invalid_frontmatter} = DocumentSource.create("note.md", yaml, "Body")
      assert {:error, :invalid_frontmatter} = DocumentSource.edit("note.md", "Old", yaml, "New")
    end
  end

  test "ordinary creation and explicit edited types require a nonempty string concept type" do
    for type <- ["[Note]", "null", "''", "'   '", "42", "true", "{}"] do
      yaml = "type: #{type}"
      assert {:error, :invalid_frontmatter} = DocumentSource.create("note.md", yaml, "Body")

      assert {:error, :invalid_frontmatter} =
               DocumentSource.edit("note.md", "Old", yaml, "New")
    end

    assert {:ok, plain} = DocumentSource.edit("note.md", "Old", "title: Plain", "New")
    assert %{kind: :markdown, frontmatter: %{"title" => "Plain"}} = Okf.parse("note.md", plain)

    assert {:ok, _} = DocumentSource.create("index.md", "type: null", "# Bundle")
  end

  test "malformed HTTP frontmatter parameters return validation errors" do
    for yaml <- [nil, %{"type" => "Note"}, ["type: Note"], 42] do
      assert {:error, :invalid_frontmatter} = DocumentSource.create("note.md", yaml, "Body")
      assert {:error, :invalid_frontmatter} = DocumentSource.edit("note.md", "Old", yaml, "New")
    end
  end

  test "an unchanged edit round trips comments, aliases, field order and delimiters exactly" do
    for raw <- [
          "---\r\n# keep\r\ntype: Novel\r\nx: &x {nested: [yes, 42]}\r\ny: *x\r\n---\r\nBody\r\n",
          "---\ntype: Note\nx: 1\n---",
          "---\ntype: Custom\n---\nBody without a final newline"
        ] do
      fields = DocumentSource.fields("note.md", raw)
      assert {:ok, ^raw} = DocumentSource.edit("note.md", raw, fields.frontmatter, fields.body)
    end
  end

  test "browser-normalized text restores original CRLF without rewriting YAML" do
    original = "---\r\ntype: Custom # comment\r\nx-unknown: true\r\n---\r\nOld\r\n"
    yaml = "type: Custom # comment\nx-unknown: true\n"
    expected = String.replace(original, "Old", "New")
    assert {:ok, ^expected} = DocumentSource.edit("note.md", original, yaml, "New\n")
  end

  test "editing body preserves mixed original YAML and body newline styles" do
    original = "---\r\ntype: Custom\r\nx: 1\r\n---\r\nOld\n"
    expected = String.replace(original, "Old", "New")

    assert {:ok, ^expected} =
             DocumentSource.edit("note.md", original, "type: Custom\nx: 1\n", "New\n")
  end

  test "plain Markdown edits stay without frontmatter and retain line endings" do
    assert {:ok, "New\r\nline\r\n"} =
             DocumentSource.edit("note.md", "Old\r\nline\r\n", "", "New\nline\n")

    assert {:ok, "# Body\n"} = DocumentSource.edit("note.md", "# Body\n", "", "# Body\n")
  end

  test "browser editing mixed LF and CRLF preserves the unmodified lines and EOF" do
    original = "---\ntype: Note\n---\nTitle\nFirst\r\nSecond\r\nFooter\nTail"
    yaml = "type: Note\n"

    for {body, expected} <- [
          {"Title\nFirst\nSecond\nFooter\nTail", original},
          {"Updated\nFirst\nSecond\nFooter\nTail!",
           String.replace(original, "Title", "Updated") <> "!"},
          {"Title\nFirst\nAdded\nSecond\nFooter\nTail",
           String.replace(original, "Second", "Added\r\nSecond")},
          {"Title\nSecond\nFooter\nTail", String.replace(original, "First\r\n", "")}
        ] do
      assert {:ok, ^expected} = DocumentSource.edit("note.md", original, yaml, body)
    end
  end

  test "root bundle metadata remains authored during body edits" do
    yaml = "okf_version: '0.3'\ntitle: Library\nx-bundle: {custom: value}\n"
    original = "---\n" <> yaml <> "---\nOld"
    assert {:ok, updated} = DocumentSource.edit("index.md", original, yaml, "New")
    assert updated == "---\n" <> yaml <> "---\nNew"
  end

  test "raw editing can repair malformed metadata without adding defaults" do
    original = "---\nx: [broken\n---\nOld"
    repaired = "---\nx: [fixed]\n---\nNew"
    assert {:ok, ^repaired} = DocumentSource.edit("note.md", original, "", repaired)
    assert {:error, :invalid_frontmatter} = DocumentSource.edit("note.md", original, "", original)
    assert {:ok, "# Fixed"} = DocumentSource.edit("docs/index.md", original, "", "# Fixed")
  end
end
