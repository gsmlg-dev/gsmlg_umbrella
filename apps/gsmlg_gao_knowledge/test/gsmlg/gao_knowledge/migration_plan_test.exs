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

  test "blocks a curated note beneath the generated root catalog" do
    assert {:ok, plan} =
             Plan.build(snapshot([note(@note, "Body")], []), %{@note => "index.md/foo.md"})

    assert %{path: "index.md"} = item(plan, "catalog", "index")
    assert %{path: "index.md/foo.md"} = item(plan, "note", @note)

    assert [
             %{
               code: "filesystem_collision",
               path: "index.md/foo.md",
               reason: "index.md",
               severity: :error
             }
           ] = plan.diagnostics
  end

  test "blocks attachment paths that occupy both a file and its directory" do
    assets = [
      Map.put(attachment(@note, "cover"), "original_path", "./cover"),
      Map.put(attachment(@note, "image"), "original_path", "./cover/image.png")
    ]

    assert {:ok, plan} = Plan.build(snapshot([note(@note, "Body")], assets), %{})
    assert %{path: "notes/" <> @note <> "/cover"} = item(plan, "attachment", "cover")

    assert %{path: "notes/" <> @note <> "/cover/image.png"} =
             item(plan, "attachment", "image")

    assert [
             %{
               code: "filesystem_collision",
               path: "notes/" <> @note <> "/cover/image.png",
               reason: "notes/" <> @note <> "/cover",
               severity: :error
             }
           ] = plan.diagnostics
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

  test "rewrites only mapped known frontmatter scalars in block and flow YAML" do
    headers = [
      "# keep\r\ntype: Note\r\nresource: './image%20one.png?raw=1#part' # comment\r\nsources: {resource: ./image%20one.png, scope: all queries in project X}\r\ncomputation: \"./image%20one.png\"\r\nexecutor: {resource: ./image%20one.png}\r\nattester:\r\n  resource: ./image%20one.png\r\nsuperseded_by: /api/notes/#{@other_note}#section\r\nx-extra: {resource: ./image%20one.png}\r\n",
      "{type: Note, resource: './image%20one.png?raw=1#part', sources: [{resource: ./image%20one.png}], computation: \"./image%20one.png\", executor: {resource: ./image%20one.png}, attester: {resource: ./image%20one.png}, superseded_by: /api/notes/#{@other_note}#section, x-extra: {resource: ./image%20one.png}}\r\n"
    ]

    for header <- headers do
      raw = "---\r\n" <> header <> "---\r\nBody without EOF newline"

      assert {:ok, plan} =
               Plan.build(
                 snapshot([note(@note, raw), note(@other_note, "Other")], [attachment(@note)]),
                 %{}
               )

      assert [] = plan.diagnostics

      assert %{original: ^raw, bytes: bytes, metadata: %{"reference_rewrites" => rewrites}} =
               item(plan, "note", @note)

      assert length(rewrites) == 6
      assert bytes =~ "resource: './#{@note}/image%20one.png?raw=1#part'"
      assert bytes =~ "x-extra: {resource: ./image%20one.png}"
      assert String.ends_with?(bytes, "---\r\nBody without EOF newline")

      assert %{
               frontmatter: %{
                 "computation" => "./" <> @note <> "/image%20one.png",
                 "superseded_by" => "./" <> @other_note <> ".md#section"
               }
             } = Okf.parse("notes/#{@note}.md", bytes)
    end
  end

  test "frontmatter inventory copies a deleted owner's required file and diagnoses missing bytes" do
    deleted = %{note(@note, "Deleted bytes") | "deleted_at" => "2026-12-01T00:00:00Z"}
    destination = "/api/gao_notes/#{@note}/attachments/image%20one.png"

    fields = [
      "resource: #{destination}",
      "sources: {resource: #{destination}}",
      "computation: #{destination}",
      "executor: {resource: #{destination}}",
      "attester: {resource: #{destination}}",
      "superseded_by: #{destination}"
    ]

    for field <- fields do
      live = note(@other_note, "---\ntype: Note\n#{field}\n---\nBody")
      assert {:ok, plan} = Plan.build(snapshot([deleted, live], [attachment(@note)]), %{})
      assert [] = plan.diagnostics
      assert %{state: "retained", path: nil} = item(plan, "note", @note)

      assert %{state: "pending", path: "notes/" <> @note <> "/image one.png"} =
               item(plan, "attachment", @attachment)

      missing = Map.put(attachment(@note), "error", "missing_bytes")
      assert {:ok, failed} = Plan.build(snapshot([deleted, live], [missing]), %{})

      assert Enum.any?(
               failed.diagnostics,
               &match?(%{code: "missing_bytes", severity: :error}, &1)
             )
    end
  end

  test "blocks a mapped YAML scalar when preserving its syntax cannot be verified" do
    raw = "---\ntype: Note\nresource: >-\n  ./image%20one.png\nx-extra: keep\n---\nBody"
    assert {:ok, plan} = Plan.build(snapshot([note(@note, raw)], [attachment(@note)]), %{})

    assert [
             %{
               code: "unverifiable_frontmatter_reference",
               field: ["resource"],
               target: "./image%20one.png",
               severity: :error
             }
           ] = plan.diagnostics

    assert %{state: "invalid", original: ^raw, bytes: nil} = item(plan, "note", @note)
  end

  test "rewrites complete Markdown destination spans and container reference definitions" do
    body =
      "[balanced](./diagram(v1).png \"title\")\n" <>
        "[escaped](./diagram\\(v1\\).png#part) [angle](<./diagram(v1).png?raw=1>)\n\n" <>
        "> [quote][q]\n>\n> [q]: ./diagram(v1).png \"quoted\"\n\n" <>
        "- [list][l]\n\n  [l]: ./diagram(v1).png\n\n" <>
        "`[literal](./diagram(v1).png)`\n\n```md\n[x](./diagram(v1).png)\n```\n\n" <>
        "<!-- [hidden](./diagram(v1).png) -->\n"

    asset = %{attachment(@note) | "original_path" => "./diagram(v1).png"}
    assert {:ok, plan} = Plan.build(snapshot([note(@note, body)], [asset]), %{})
    assert [] = plan.diagnostics
    assert %{bytes: bytes} = item(plan, "note", @note)
    assert bytes =~ "[balanced](./#{@note}/diagram%28v1%29.png \"title\")"
    assert bytes =~ "[escaped](./#{@note}/diagram%28v1%29.png#part)"
    assert bytes =~ "> [q]: ./#{@note}/diagram%28v1%29.png \"quoted\""
    assert bytes =~ "  [l]: ./#{@note}/diagram%28v1%29.png"
    assert bytes =~ "`[literal](./diagram(v1).png)`"
    assert bytes =~ "[x](./diagram(v1).png)\n```"
    assert bytes =~ "<!-- [hidden](./diagram(v1).png) -->"
  end

  test "keeps literal percent names distinct from decoded names" do
    body = "[literal](./image%2520one.png) [space](./image%20one.png)"

    assets = [
      attachment(@note),
      %{attachment(@note, "percent") | "original_path" => "./image%20one.png"}
    ]

    assert {:ok, plan} = Plan.build(snapshot([note(@note, body)], assets), %{})
    assert [] = plan.diagnostics
    assert %{bytes: bytes} = item(plan, "note", @note)
    assert bytes =~ "[literal](./#{@note}/image%2520one.png) [space](./#{@note}/image%20one.png)"
  end

  test "storage identities and aliased known fields retain their distinct source mappings" do
    deleted = %{note(@note, "Deleted") | "deleted_at" => "2026-12-01T00:00:00Z"}

    raw =
      "---\ntype: Note\nsources: {resource: /files/#{@storage}}\nx-extra: ./image%20one.png\n---\nBody"

    assert {:ok, plan} =
             Plan.build(snapshot([deleted, note(@other_note, raw)], [attachment(@note)]), %{})

    assert [] = plan.diagnostics

    assert %{state: "pending", path: "notes/" <> @note <> "/image one.png"} =
             item(plan, "attachment", @attachment)

    assert %{bytes: bytes} = item(plan, "note", @other_note)
    assert bytes =~ "sources: {resource: ./#{@note}/image%20one.png}"
    assert bytes =~ "x-extra: ./image%20one.png"

    aliased =
      "---\ntype: Note\nx-original: &target ./image%20one.png\nresource: *target\n---\nBody"

    assert {:ok, blocked} = Plan.build(snapshot([note(@note, aliased)], [attachment(@note)]), %{})

    assert [%{code: "unverifiable_frontmatter_reference", field: ["resource"], severity: :error}] =
             blocked.diagnostics

    assert %{original: ^aliased, state: "invalid", bytes: nil} = item(blocked, "note", @note)
  end

  test "frontmatter source positions preserve unicode and escaped quoted scalar syntax" do
    raw =
      "---\ntype: Note\ntitle: ü\nsources: [{title: ü, resource: \"./image%20one.png\", x-extension: {resource: './image%20one.png'}}]\nresource: \"./image%20one.png\\u0023part\"\n---\nBody"

    assert {:ok, plan} = Plan.build(snapshot([note(@note, raw)], [attachment(@note)]), %{})
    assert [] = plan.diagnostics
    assert %{bytes: bytes} = item(plan, "note", @note)

    assert bytes =~
             "title: ü, resource: \"./#{@note}/image%20one.png\", x-extension: {resource: './image%20one.png'}"

    assert bytes =~ "resource: \"./#{@note}/image%20one.png#part\""
  end

  test "leaves definition-looking paragraph text unchanged beside a live reference" do
    body = "[used][r]\n\n[r]: ./image%20one.png\n\nordinary text\n[example]: ./image%20one.png\n"
    assert {:ok, plan} = Plan.build(snapshot([note(@note, body)], [attachment(@note)]), %{})
    assert [] = plan.diagnostics
    assert %{bytes: bytes} = item(plan, "note", @note)
    assert bytes =~ "[r]: ./#{@note}/image%20one.png"
    assert bytes =~ "ordinary text\n[example]: ./image%20one.png"
  end

  test "rewrites wrapped reference definitions and escaped closing brackets in labels" do
    bodies = [
      "[asset][r]\n\n[r]:\n  ./image%20one.png?raw=1#part \"keep\"\n",
      "> [asset][r]\n>\n> [r]:\n>   ./image%20one.png?raw=1#part \"keep\"\n",
      "- [asset][r]\n\n  [r]:\n    ./image%20one.png?raw=1#part \"keep\"\n",
      "[asset][r\\]]\n\n[r\\]]: ./image%20one.png?raw=1#part \"keep\"\n",
      "> [r]:\n>   ./image%20one.png?raw=1#part \"keep\"\n>\n> [asset][r]\n",
      "- [r]:\n    ./image%20one.png?raw=1#part \"keep\"\n\n  [asset][r]\n"
    ]

    for body <- bodies do
      assert {:ok, %{nodes: [_ | _]}} = MDEx.parse_document(body)
      assert {:ok, plan} = Plan.build(snapshot([note(@note, body)], [attachment(@note)]), %{})
      assert [] = plan.diagnostics
      assert %{bytes: bytes} = item(plan, "note", @note)

      assert String.ends_with?(
               bytes,
               String.replace(body, "./image%20one.png", "./#{@note}/image%20one.png")
             )
    end
  end

  test "keeps the OKF YAML depth boundary during source-position reference rewrites" do
    nested = Enum.reduce(1..31, "leaf", fn _level, value -> %{"n" => value} end)

    raw =
      "---\n{type: Note, resource: ./image%20one.png, x-deep: #{JSON.encode!(nested)}}\n---\nBody"

    assert %{frontmatter_status: :valid} = Okf.parse("input.md", raw)
    assert {:ok, plan} = Plan.build(snapshot([note(@note, raw)], [attachment(@note)]), %{})
    assert [] = plan.diagnostics
    assert %{bytes: bytes} = item(plan, "note", @note)
    assert bytes =~ "x-deep: #{JSON.encode!(nested)}"
    assert bytes =~ "resource: ./#{@note}/image%20one.png"

    too_deep = String.replace(raw, JSON.encode!(nested), JSON.encode!(%{"n" => nested}))
    assert %{frontmatter_status: :invalid} = Okf.parse("input.md", too_deep)

    assert {:ok, blocked} =
             Plan.build(snapshot([note(@note, too_deep)], [attachment(@note)]), %{})

    assert [%{code: "malformed_frontmatter", severity: :error}] = blocked.diagnostics
  end

  test "selects the inline destination when its title also contains mapped link-looking text" do
    body = "[asset](./image%20one.png \"title ](./image%20one.png literal\")"
    assert {:ok, plan} = Plan.build(snapshot([note(@note, body)], [attachment(@note)]), %{})
    assert [] = plan.diagnostics
    assert %{bytes: bytes} = item(plan, "note", @note)

    assert String.ends_with?(
             bytes,
             "[asset](./#{@note}/image%20one.png \"title ](./image%20one.png literal\")"
           )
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
