defmodule GSMLG.GaoKnowledge.TextTest do
  use ExUnit.Case, async: true

  alias GSMLG.GaoKnowledge.Text

  test "applies edits to the original byte positions and preserves every other byte" do
    original = "---\r\ntype: Example # 字\r\n---\r\nfirst\r\nsecond"

    edits = [
      %{"old_text" => "second", "new_text" => "end"},
      %{"old_text" => "first", "new_text" => "新"}
    ]

    assert {:ok, "---\r\ntype: Example # 字\r\n---\r\n新\r\nend"} = Text.edit(original, edits)
  end

  test "detects missing, overlapping and self-overlapping matches in the original text" do
    assert {:error, :missing_match} =
             Text.edit("once", [edit("once", "twice"), edit("none", "new")])

    assert {:error, :ambiguous_match} = Text.edit("aaa", [edit("aa", "b")])
    assert {:error, :overlapping_edits} = Text.edit("abcd", [edit("abc", "x"), edit("cd", "y")])
  end

  test "supports the existing empty file and no-op cases" do
    assert {:ok, "now"} = Text.edit("", [edit("", "now")])
    assert {:ok, ""} = Text.edit("", [edit("", "")])
    assert {:ok, "before"} = Text.edit("before", [edit("before", "before")])
    assert {:error, :invalid_edit} = Text.edit("before", [edit("", "new")])
  end

  test "a long line continues on the same line at a UTF-8 boundary" do
    assert {:ok, %{text: "字", start_line: 1, end_line: 1, next: {3, 1}, byte_count: 3}} =
             Text.read("字好\r\nlast", {:line, 1}, 1, 4)

    assert {:ok, %{text: "好\r\n", start_line: 1, end_line: 1, next: {8, 2}}} =
             Text.read("字好\r\nlast", {:offset, 3, 1}, 1, 16)

    assert {:ok, %{text: "last", start_line: 2, end_line: 2, next: nil}} =
             Text.read("字好\r\nlast", {:offset, 8, 2}, 1, 4)
  end

  test "inaccessible lines and binary data get explicit errors" do
    assert {:error, :range_unavailable} = Text.read("a\n", {:line, 2}, 1, 4)
    assert {:error, :limit_exceeded} = Text.read("字", {:line, 1}, 1, 1)
    assert {:error, :unsupported_media} = Text.read(<<255>>, {:line, 1}, 1, 4)
    assert {:ok, %{text: "", next: nil}} = Text.read("", {:line, 1}, 1, 4)
  end

  test "only the admin document path reads and replaces up to four MiB" do
    full = :binary.copy("a", 4_194_304)
    assert {:ok, %{text: ^full, truncated: false}} = Text.document(full)
    assert {:ok, %{truncated: true}} = Text.document(full <> "x")
    assert {:ok, ^full} = Text.replace_document("x", full)
    assert {:error, :limit_exceeded} = Text.replace_document("x", full <> "x")
    assert {:error, :limit_exceeded} = Text.replace_document(full <> "x", "x")
    assert {:error, :unsupported_media} = Text.replace_document("x", "bad\0")
    assert {:error, :invalid_range} = Text.read(full, {:line, 1}, 10_001, 262_144)
    assert {:error, :invalid_range} = Text.read(full, {:line, 1}, 1, 262_145)
    assert {:error, :limit_exceeded} = Text.edit("x", [edit("x", full)])
  end

  defp edit(old, new), do: %{"old_text" => old, "new_text" => new}
end
