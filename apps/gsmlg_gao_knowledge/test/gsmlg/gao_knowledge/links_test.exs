defmodule GSMLG.GaoKnowledge.LinksTest do
  use ExUnit.Case, async: true

  alias GSMLG.GaoKnowledge.{Links, Okf}

  test "resolves percent encoding, queries, parent segments, fragments and bundle root" do
    assert {:ok, %{path: "Notes/你好 #1.md", query: "raw=true", fragment: "Part 2"}} =
             Links.resolve(
               "Notes/Deep/source.md",
               "../%E4%BD%A0%E5%A5%BD%20%231.md?raw=true#Part%202"
             )

    assert {:ok, %{path: "Shared/hello+world.svg"}} =
             Links.resolve("Notes/Deep/source.md", "/Shared/hello+world.svg")

    assert {:ok, %{path: "Notes/Deep/source.md", fragment: "anchor"}} =
             Links.resolve("Notes/Deep/source.md", "#anchor")

    assert {:ok, %{path: "Notes/%2e%2e.md"}} = Links.resolve("Notes/source.md", "%252e%252e.md")
    assert {:external, :outside_bundle} = Links.resolve("root.md", "%2e%2e/root.md")
    assert {:external, :uri} = Links.resolve("root.md", "//example.org/note.md")
    assert {:external, :uri} = Links.resolve("root.md", "https://example.org/a.md")
    assert {:error, :invalid_target} = Links.resolve("root.md", "nested%2Fa.md")
    assert {:error, :invalid_target} = Links.resolve("root.md", "bad%zz.md")
  end

  test "uses a Markdown AST and separates concept edges, file links, and broken references" do
    source = """
    ---
    type: Note
    sources:
      - resource: all queries in project X
      - resource: ../source.md
    executor: {resource: /shared/run.sql}
    ---
    [Doc][doc] ![Image](/shared/diagram.svg) [Missing](missing.md)
    [Folder](../shared/) [About](/README.md) [[wiki]]
    [Self](#anchor) [Outside](../../outside.md)
    `[code](not-a-link.md)`

    [doc]: /notes/current/subnote.md#target
    """

    parsed = Okf.parse("notes/current.md", source)

    assert Enum.any?(
             Links.project(parsed),
             &match?(
               %{
                 raw_target: "missing.md",
                 target_path: "notes/missing.md",
                 kind: :unresolved,
                 diagnostic: nil
               },
               &1
             )
           )

    inventory = %{
      "notes/current/subnote.md" => :concept,
      "source.md" => :concept,
      "README.md" => :markdown,
      "shared/diagram.svg" => :asset,
      "shared/run.sql" => :asset
    }

    assert [
             %{
               kind: :concept,
               target_path: "notes/current/subnote.md",
               fragment: "target",
               origin: :markdown
             },
             %{kind: :file, target_path: "shared/diagram.svg", origin: :image},
             %{kind: :broken, target_path: "notes/missing.md", diagnostic: :broken_link},
             %{kind: :directory, target_path: "shared"},
             %{kind: :file, target_path: "README.md"},
             %{kind: :self, target_path: "notes/current.md"},
             %{kind: :external, diagnostic: :outside_bundle},
             %{kind: :concept, target_path: "source.md", origin: ["sources", 1, "resource"]},
             %{kind: :file, target_path: "shared/run.sql", origin: ["executor", "resource"]}
           ] = Links.project(parsed, inventory)
  end
end
