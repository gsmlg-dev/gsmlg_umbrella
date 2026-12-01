defmodule GSMLG.GaoKnowledge.MigrationPlanTest do
  use ExUnit.Case, async: true

  alias GSMLG.GaoKnowledge.Migration.Plan
  alias GSMLG.GaoKnowledge.Okf

  @note "13833c14-68a2-4f4f-9b13-08402b173730"
  @other_note "ebacccfa-b1cf-40d7-9b52-c0cd8442708e"
  @attachment "legacy-attachment"
  @storage "cbe4279a-088c-4f4a-9e42-2a36ac0f505e"

  test "uses stable paths for duplicate titles and preserves separately scoped file identities" do
    first = note(@note, "Body")
    second = note(@other_note, "Body")

    source = snapshot([first, second], [attachment(@note), attachment(@other_note, "other-id")])
    assert {:ok, plan} = Plan.build(source, %{})
    assert {:ok, reordered} = Plan.build(%{source | notes: [second, first]}, %{})
    assert plan.checkpoint == reordered.checkpoint
    assert plan.items == reordered.items
    assert plan.diagnostics == []

    assert %{path: "notes/" <> @note <> ".md"} = item(plan, "note", @note)
    assert %{path: "notes/" <> @other_note <> ".md"} = item(plan, "note", @other_note)

    assert %{
             path: "notes/" <> @note <> "/image one.png",
             metadata: %{
               "api_id" => "api-attachment",
               "storage_file_id" => @storage,
               "original_path" => "./image one.png",
               "original_key" => "legacy/object"
             }
           } = item(plan, "attachment", @attachment)

    assert %{path: "notes/" <> @other_note <> "/image one.png"} =
             item(plan, "attachment", "other-id")
  end

  test "archives deleted notes and diagnosed attachments without publishing them" do
    deleted = %{note(@note, "Deleted bytes") | "deleted_at" => "2026-12-01T00:00:00Z"}
    live_attachment = Map.put(attachment(@other_note, "other-id"), "error", "missing_bytes")

    assert {:ok, plan} =
             Plan.build(
               snapshot([deleted, note(@other_note, "Body")], [attachment(@note), live_attachment]),
               %{}
             )

    assert %{path: nil, original: "Deleted bytes", state: "retained"} =
             item(plan, "note", @note)

    assert %{path: nil, state: "retained"} = item(plan, "attachment", @attachment)
    assert %{state: "invalid"} = item(plan, "attachment", "other-id")

    assert [%{code: "missing_bytes", identity: "other-id", severity: :error}] = plan.diagnostics
  end

  test "copies a file explicitly referenced by a live note without reviving its former owner" do
    deleted = %{note(@note, "Deleted bytes") | "deleted_at" => "2026-12-01T00:00:00Z"}
    destination = "/api/gao_notes/#{@note}/attachments/image%20one.png"
    live = note(@other_note, "[shared](#{destination})")

    assert {:ok, plan} = Plan.build(snapshot([deleted, live], [attachment(@note)]), %{})
    assert [] = plan.diagnostics
    assert %{state: "retained", path: nil} = item(plan, "note", @note)

    assert %{state: "pending", path: "notes/" <> @note <> "/image one.png"} =
             item(plan, "attachment", @attachment)

    assert %{bytes: converted} = item(plan, "note", @other_note)
    assert converted =~ "[shared](./#{@note}/image%20one.png)"
  end

  test "rejects curated mapping collisions and unsafe canonical paths" do
    source = snapshot([note(@note, "Body"), note(@other_note, "Other")], [])

    assert {:ok, plan} =
             Plan.build(source, %{@note => "shared.md", @other_note => "shared.md"})

    assert [%{code: "target_collision", path: "shared.md", severity: :error}] = plan.diagnostics

    for path <- ["../outside.md", "nested//one.md", ".internal/note.md", "notes/index.md"] do
      assert {:ok, plan} = Plan.build(source, %{@note => path})
      assert [%{code: "invalid_note_path", identity: @note, severity: :error}] = plan.diagnostics
    end

    assert {:error, {:unknown_note_paths, ["missing"]}} =
             Plan.build(source, %{"missing" => "valid.md"})
  end

  test "adds migration fields to valid frontmatter and preserves exact authored YAML and labels" do
    raw =
      "---\r\n# authored comment\r\ntitle: Authored title\r\nx-extra: {variant: [one, two]}\r\n---\r\nOriginal body without EOF line break"

    assert {:ok, plan} = Plan.build(snapshot([note(@note, raw)], []), %{})
    assert plan.diagnostics == []
    assert %{bytes: converted, original: ^raw} = item(plan, "note", @note)

    assert converted =~
             "# authored comment\r\ntitle: Authored title\r\nx-extra: {variant: [one, two]}\r\n"

    assert String.ends_with?(converted, "---\r\nOriginal body without EOF line break")

    assert %{
             frontmatter: %{
               "type" => "Note",
               "title" => "Authored title",
               "x-extra" => %{"variant" => ["one", "two"]},
               "x-gsmlg-labels" => [%{"key" => "Build Number", "value" => "0010"}],
               "x-gsmlg-legacy" => %{"id" => @note, "api_id" => @note}
             }
           } = Okf.parse("migrated.md", converted)

    assert %{bytes: index} = item(plan, "catalog", "index")

    assert %{
             frontmatter: %{
               "x-gsmlg-label-settings" => [
                 %{"name" => "Build Number", "color" => "red", "metadata" => %{"width" => 4}}
               ]
             }
           } = Okf.parse("index.md", index)
  end

  test "retains invalid or conflicting authored metadata for an explicit repair" do
    for {authored, code} <- [
          {"type: ''", "invalid_existing_type"},
          {"type: [Note]", "invalid_existing_type"},
          {"type: Note\ntype: Duplicate", "malformed_frontmatter"},
          {"type: Note\nx-gsmlg-labels: [authored]", "frontmatter_conflict"}
        ] do
      content = "---\n" <> authored <> "\n---\nBody"
      assert {:ok, plan} = Plan.build(snapshot([note(@note, content)], []), %{})
      assert [%{code: ^code, identity: @note, severity: :error}] = plan.diagnostics
      assert %{original: ^content, bytes: nil, state: "invalid"} = item(plan, "note", @note)
    end
  end

  test "keeps existing valid type and accepts a root flow mapping" do
    content = "---\n{type: Existing, x-field: {unknown: true}}\n---\nBody"
    assert {:ok, plan} = Plan.build(snapshot([note(@note, content)], []), %{})
    assert [] = plan.diagnostics
    assert %{bytes: bytes} = item(plan, "note", @note)
    assert bytes =~ "type: Existing, x-field: {unknown: true}"

    assert %{frontmatter: %{"type" => "Existing", "x-field" => %{"unknown" => true}}} =
             Okf.parse("migrated.md", bytes)
  end

  test "rewrites mapped Markdown and embedded destinations and preserves literal mentions" do
    body =
      "ü ![image](<./image one.png> \"keep\") [reference][r]\r\n\r\n" <>
        "[r]: ./image%20one.png#part\r\n\r\n" <>
        "<img src=\"./image%20one.png\" alt=\"preserve\">\r\n\r\n" <>
        "`[literal](./image%20one.png)`\r\n\r\n" <>
        "```md\r\n[code]: ./image%20one.png\r\n```\r\n\r\n" <>
        "[unknown](missing.md) [external](https://example.test/image%20one.png)"

    source = snapshot([note(@note, body)], [attachment(@note)])
    assert {:ok, plan} = Plan.build(source, %{@note => "projects/architecture.md"})

    assert [%{code: "unresolved_reference", severity: :warning, target: "missing.md"}] =
             plan.diagnostics

    assert %{bytes: converted, metadata: %{"reference_rewrites" => rewrites}} =
             item(plan, "note", @note)

    assert length(rewrites) == 3
    assert converted =~ ~s|![image](<./architecture/image%20one.png> "keep")|
    assert converted =~ "[r]: ./architecture/image%20one.png#part\r\n"
    assert converted =~ ~s(<img src="./architecture/image%20one.png" alt="preserve">)
    assert converted =~ "`[literal](./image%20one.png)`"
    assert converted =~ "[code]: ./image%20one.png\r\n"
    assert converted =~ "[unknown](missing.md) [external](https://example.test/image%20one.png)"
  end

  defp note(id, body) do
    %{
      "id" => id,
      "api_id" => id,
      "title" => "Repeated Title",
      "content" => body,
      "deleted_at" => nil,
      "revision" => 2,
      "labels" => [%{"key" => "Build Number", "value" => "0010", "status" => "valid"}]
    }
  end

  defp attachment(note_id, id \\ @attachment) do
    %{
      "id" => id,
      "api_id" => "api-attachment",
      "note_id" => note_id,
      "storage_file_id" => @storage,
      "original_path" => "./image one.png",
      "original_key" => "legacy/object",
      "mime" => "image/png",
      "byte_size" => 3,
      "digest" => "sha256-digest"
    }
  end

  defp snapshot(notes, attachments) do
    %{
      source_identity: "legacy-storage",
      notes: notes,
      attachments: attachments,
      labels: [
        %{
          "name" => "Build Number",
          "color" => "red",
          "description" => "Keep leading zeroes",
          "value_type" => "number",
          "metadata" => %{"width" => 4}
        }
      ],
      categories: [],
      history: %{"digest" => "historical"}
    }
  end

  defp item(plan, kind, identity) do
    Enum.find(plan.items, &(&1.kind == kind and &1.identity == identity))
  end
end
