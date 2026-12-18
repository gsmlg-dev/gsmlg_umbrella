defmodule GSMLG.GaoKnowledge.OkfTest do
  use ExUnit.Case, async: true

  alias GSMLG.GaoKnowledge.{Okf, Path}

  test "API diagnostics count the encoded bytes including escaped text and delimiters" do
    entry = %{code: :invalid_metadata, message: String.duplicate("\n", 2_100)}
    assert {[entry], false} == Okf.bounded_diagnostics([entry])
    assert {[entry], true} == Okf.bounded_diagnostics([entry, entry])
    assert {[], true} == Okf.bounded_diagnostics([%{message: String.duplicate("x", 8_192)}])
    assert {[], false} == Okf.bounded_diagnostics([])
  end

  test "keeps exact paths and derives the conventional directory from the basename" do
    assert Path.validate("Notes/é 1.md") == {:ok, "Notes/é 1.md"}
    assert Path.validate(" %2e%2e#.md ") == {:ok, " %2e%2e#.md "}
    assert Path.supporting_directory("Notes/é 1.md") == "Notes/é 1/"

    for {path, directory, kind} <- [
          {"index.md", "index/", :index},
          {"log.md", "log/", :log},
          {"docs/index.md", "docs/index/", :index},
          {"docs/log.md", "docs/log/", :log},
          {"docs/design.v2.md", "docs/design.v2/", :markdown},
          {"docs/%2e%2e.md", "docs/%2e%2e/", :markdown}
        ] do
      assert Path.supporting_directory(path) == directory
      assert Path.format(path) == kind
    end

    for path <- ["LICENSE", "docs/data", ".hidden.md", "docs/.hidden/a.md", "a/../b.md"] do
      assert Path.supporting_directory(path) == nil
    end

    for invalid <- [
          "",
          "/etc/a.md",
          "C:/a.md",
          "a\\b.md",
          "a/../b.md",
          "a//b.md",
          "a/",
          "a\0.md",
          <<255>>
        ] do
      assert Path.validate(invalid) == {:error, :invalid_path}
    end
  end

  test "accepts unknown types, optional titles and an empty body under a supporting directory" do
    raw =
      "---\r\ntype: Novel Type # authored comment\r\nx-peer: {nested: [yes, 42, \"0042\"]}\r\n---"

    assert %{
             kind: :concept,
             path: "Notes/A/é.md",
             concept_id: "Notes/A/é",
             body: "",
             raw: ^raw,
             frontmatter_status: :valid,
             metadata: %{type: "Novel Type", title: nil},
             frontmatter: %{"x-peer" => %{"nested" => ["yes", 42, "0042"]}},
             diagnostics: []
           } = Okf.parse("Notes/A/é.md", raw)
  end

  test "classifies ordinary Markdown, binary files, reserved files, and hidden keys" do
    assert %{kind: :markdown, body: "# Intro\n", frontmatter_status: :absent} =
             Okf.parse("README.md", "# Intro\n")

    assert %{kind: :asset, raw: <<255, 0>>, body: nil} = Okf.parse("notes/a.bin", <<255, 0>>)
    assert %{kind: :excluded} = Okf.parse("docs/.private/note.md", "---\ntype: Note\n---")

    assert %{kind: :unsupported, diagnostics: [%{code: :unsupported_path}]} =
             Okf.parse("a//b.md", "text")

    assert %{kind: :index, concept_id: nil, metadata: %{title: "Bundle", okf_version: "0.3"}} =
             Okf.parse("index.md", "---\nokf_version: \"0.3\"\ntitle: Bundle\ntype: ignored\n---")

    for {path, kind} <- [{"notes/index.md", :index}, {"log.md", :log}] do
      assert %{kind: ^kind, frontmatter: nil, diagnostics: [%{code: :reserved_frontmatter}]} =
               Okf.parse(path, "---\ntype: Note\n---\nbody")
    end
  end

  test "preserves malformed frontmatter bytes and reports a duplicate key at the file location" do
    raw = "---\r\ntype: Note\r\nx-peer: {nested: {name: one, name: two}}\r\n---\r\nβody"

    assert %{
             kind: :markdown,
             raw: ^raw,
             body: "βody",
             frontmatter_status: :invalid,
             frontmatter_raw: "type: Note\r\nx-peer: {nested: {name: one, name: two}}\r\n",
             body_offset: offset,
             diagnostics: [
               %{
                 code: :duplicate_key,
                 location: %{line: 3, column: _},
                 field: ["x-peer", "nested"]
               }
             ]
           } = Okf.parse("note.md", raw)

    assert binary_part(raw, offset, byte_size("βody")) == "βody"
  end

  test "keeps unclosed, wrong-shaped, and invalid UTF-8 input available through raw bytes" do
    unclosed = "---\ntype: Note\nbody"

    assert %{
             raw: ^unclosed,
             frontmatter_status: :invalid,
             body_offset: nil,
             diagnostics: [%{code: :unclosed_frontmatter}]
           } =
             Okf.parse("note.md", unclosed)

    assert %{frontmatter_status: :invalid, diagnostics: [%{code: :frontmatter_not_mapping}]} =
             Okf.parse("note.md", "---\n[list]\n---")

    assert %{kind: :markdown, raw: <<255>>, body: nil, diagnostics: [%{code: :invalid_utf8}]} =
             Okf.parse("note.md", <<255>>)
  end

  test "bounds YAML aliases and preserves the original when a limit is exceeded" do
    yaml = "---\ntype: Note\nx-one: &one [1, 2, 3]\nx-many: [*one, *one, *one, *one]\n---\ntext"

    assert %{raw: ^yaml, body: "text", diagnostics: [%{code: :limit_exceeded}]} =
             Okf.parse("note.md", yaml, max_yaml_nodes: 15)
  end

  test "retains YAML values and reports fields PostgreSQL text and JSONB cannot store faithfully" do
    raw = "---\ntype: Note\nx: {1: one, \"1\": string, plus: .inf, nul: \"\\0\"}\n---\nBody\0"

    assert %{
             kind: :concept,
             raw: ^raw,
             body: "Body\0",
             body_projection: nil,
             frontmatter: %{
               "x" => %{1 => "one", "1" => "string", "plus" => :infinity, "nul" => "\0"}
             },
             frontmatter_projection: %{"type" => "Note", "x" => %{"1" => "string"}},
             diagnostics: diagnostics
           } = Okf.parse("note.md", raw)

    assert Enum.map(diagnostics, & &1.code) == List.duplicate(:unprojectable_value, 4)
  end

  test "projects single-item metadata and only current verification events" do
    raw = """
    ---
    type: Note
    title: null
    tags: a,b
    status: future-status
    stale_after: invalid
    generated: {by: test/1, at: 2026-01-03}
    verified:
      - {by: 'human:older', at: 2026-01-02}
      - {by: 'team:newer', at: '2026-01-03T01:00:00+01:00'}
      - {by: 'human:missing-date'}
    sources: {resource: all queries in project X, x-extra: retained}
    parameters: {name: region, type: string}
    ---
    """

    assert %{
             metadata: %{
               tags: ["a,b"],
               title: nil,
               status: "future-status",
               trust_tier: :machine_confirmed,
               stale_after: :invalid,
               sources: [%{"resource" => "all queries in project X", "x-extra" => "retained"}],
               parameters: [%{"name" => "region", "required" => false}]
             },
             diagnostics: diagnostics
           } = parsed = Okf.parse("note.md", raw)

    refute Okf.fresh?(parsed, ~U[2026-01-01 00:00:00Z])
    assert Enum.any?(diagnostics, &match?(%{code: :invalid_metadata, field: ["verified", 2]}, &1))
  end

  test "accepts a native date timestamp and a single current human verification" do
    raw = """
    ---
    type: Note
    status: []
    stale_after: 2026-01-02
    verified: {by: 'human:name', at: 2026-01-01}
    ---
    """

    assert %{metadata: %{trust_tier: :human_reviewed, status: "stable"}} =
             parsed = Okf.parse("note.md", raw)

    assert Okf.fresh?(parsed, ~U[2026-01-01 23:59:59Z])
    refute Okf.fresh?(parsed, ~U[2026-01-02 00:00:00Z])
  end

  test "does not infer freshness or trust from unprojectable lifecycle values" do
    raw = """
    ---
    type: Note
    status: "\\0"
    stale_after: "\\0"
    generated: "\\0"
    verified: {by: 'human:name', at: 2026-01-01}
    "\\0": retained
    ---
    """

    assert %{
             metadata: %{status: :invalid, stale_after: :invalid, trust_tier: :unverified},
             diagnostics: diagnostics
           } = parsed = Okf.parse("note.md", raw)

    refute Okf.fresh?(parsed, ~U[2026-01-01 00:00:00Z])
    refute String.contains?(Jason.encode!(diagnostics), "\\u0000")
  end

  test "retains log date groups and reports malformed dates" do
    raw = "# Log\n\n## 2026-02-03\n* Updated the plan\n\n## 2026-02-30\n* Incorrect date\n"

    assert %{
             metadata: %{log_dates: [~D[2026-02-03]]},
             diagnostics: [%{code: :invalid_log_date, location: %{line: 6}}]
           } =
             Okf.parse("plans/log.md", raw)
  end

  test "reports log date groups that are out of order" do
    raw = "## 2026-02-03\n* First group\n\n## 2026-03-03\n* Newer group\n"

    assert %{
             metadata: %{log_dates: [~D[2026-02-03], ~D[2026-03-03]]},
             diagnostics: [%{code: :log_date_order, location: %{line: 4}}]
           } =
             Okf.parse("log.md", raw)
  end
end
