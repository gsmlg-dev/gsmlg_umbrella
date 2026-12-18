defmodule GSMLG.GaoKnowledge.ArchiveTest do
  use ExUnit.Case, async: true

  alias GSMLG.GaoKnowledge.Archive

  @entries [
    {"index.md", "---\r\nokf_version: \"0.3\"\r\n---"},
    {"notes/架构.md", "---\r\ntype: Note\r\nx-example: {a: 11} # comment\r\n---\r\n正文"},
    {"notes/架构/diagram.bin", <<255, 0, 32>>},
    {"shared/example.json", "{}"}
  ]

  test "round-trips quiesced file entries in a normal ZIP archive without hidden objects" do
    assert {:ok, archive} = Archive.encode(@entries ++ [{".app/control", "private"}])
    assert {:ok, @entries} = Archive.decode(archive)

    assert {:ok, []} =
             Archive.encode([]) |> then(fn {:ok, archive} -> Archive.decode(archive) end)
  end

  test "rejects traversal, duplicate names, case collisions, and incompatible filesystem keys" do
    for {entries, code} <- [
          {[{"../out.md", "bad"}], :unsupported_path},
          {[{"a.md", "1"}, {"a.md", "2"}], :duplicate_path},
          {[{"Notes/one.md", "1"}, {"notes/two.md", "2"}], :filesystem_collision},
          {[{"Notes", "1"}, {"Notes/two.md", "2"}], :filesystem_collision},
          {[{"aux.txt", "1"}], :incompatible_filesystem_path}
        ] do
      assert {:error, [%{code: ^code, path: _}]} = Archive.encode(entries)
    end

    assert {:ok, {_, unsafe}} =
             :zip.create(~c"bundle.zip", [{~c"../outside.md", "bad"}], [:memory])

    assert {:error, [%{code: :unsupported_path, path: "../outside.md"}]} = Archive.decode(unsafe)

    assert {:ok, {_, relative}} =
             :zip.create(~c"bundle.zip", [{~c"xoutside.md", "bad"}], [:memory])

    absolute = :binary.replace(relative, "xoutside.md", "/outside.md", [:global])
    assert {:error, [%{code: :unsupported_path, path: "/outside.md"}]} = Archive.decode(absolute)
  end

  test "rejects Unix archive symlink entries" do
    {:ok, {_, archive}} = :zip.create(~c"bundle.zip", [{~c"linked", "../outside"}], [:memory])
    {offset, _} = :binary.match(archive, <<0x02014B50::little-32>>)

    <<local::binary-size(offset), central::binary-size(4), _version::16, fields::binary-size(32),
      _attributes::32, rest::binary>> = archive

    symlink =
      <<local::binary, central::binary, 0x0314::little-16, fields::binary, 0xA1FF0000::little-32,
        rest::binary>>

    assert {:error, [%{code: :unsupported_file_type, path: "linked"}]} = Archive.decode(symlink)
  end

  test "validates stored and deflated members against their expected raw byte counts" do
    bytes = :binary.copy("Évidence\0", 5000)

    assert {:ok, {_, archive}} =
             :zip.create(~c"bundle.zip", [{~c"files/notes.bin", bytes}], [
               :memory,
               {:compress, :all}
             ])

    assert {:ok, [{"files/notes.bin", ^bytes}]} = Archive.decode(archive)

    {offset, _} = :binary.match(archive, <<0x02014B50::little-32>>)
    between_size_fields = offset + 24 - 26

    <<prefix::binary-size(22), _local_size::32, between::binary-size(between_size_fields),
      _central_size::32, suffix::binary>> = archive

    assert {:error, [%{code: :invalid_archive_entry, path: "files/notes.bin"}]} =
             Archive.decode(
               <<prefix::binary, 1::little-32, between::binary, 1::little-32, suffix::binary>>
             )
  end

  test "reports conflict against existing target paths before any write" do
    assert {:ok,
            %{
              entries: [{"new.md", "source"}],
              conflicts: [%{path: "existing.md", code: :already_exists}]
            }} =
             Archive.plan_import([{"existing.md", "source"}, {"new.md", "source"}], [
               "existing.md"
             ])
  end

  test "reports Unicode normalization and directory case collisions" do
    assert {:error, [%{code: :filesystem_collision, path: "Café/diagram.bin"}]} =
             Archive.encode([{"Café/notes.md", ""}, {"Café/diagram.bin", ""}])

    assert {:ok,
            %{entries: [], conflicts: [%{code: :filesystem_collision, path: "notes/main.md"}]}} =
             Archive.plan_import([{"notes/main.md", "body"}], ["Notes/existing.md"])
  end

  test "preflight uses the archive namespace without needing file bytes" do
    assert :ok = Archive.validate_paths(~w(a ab/c))
    assert :ok = Archive.validate_paths(~w(a.md a/image.png index.md index/image.png))

    for paths <- [~w(index.md index.md/foo.md), ~w(cover/image.png cover)] do
      assert {:error, [%{code: :filesystem_collision}]} = Archive.validate_paths(paths)
    end

    assert {:error, [%{code: :incompatible_filesystem_path, path: "AUX.txt"}]} =
             Archive.validate_paths(["AUX.txt"])

    assert {:ok, [%{path: "cover", code: :filesystem_collision}]} =
             Archive.preflight_paths(["cover"], ["cover/image.png"])

    assert {:ok, [%{path: "cover/image.png", code: :filesystem_collision}]} =
             Archive.preflight_paths(["cover/image.png"], ["cover"])
  end

  test "finds just the existing files displaced by a batch of incoming paths" do
    existing = ~w(one one-more two/x two/y Docs/old.md kept/a unchanged.md)
    incoming = ~w(one/a two docs/new.md kept/b unchanged.md)
    assert {:ok, displaced?} = Archive.displacement_filter(incoming)
    assert Enum.filter(existing, displaced?) == ~w(one two/x two/y Docs/old.md)
    assert {:error, _} = Archive.displacement_filter(~w(one ONE/a))
  end

  @tag :tmp_dir
  test "imports and exports a directory without silently overwriting existing bytes", %{
    tmp_dir: root
  } do
    assert {:ok,
            %{
              written: ["index.md", "notes/架构.md", "notes/架构/diagram.bin", "shared/example.json"],
              conflicts: []
            }} =
             Archive.write_directory(root, @entries)

    assert {:ok, @entries} = Archive.read_directory(root)

    assert {:ok, %{written: [], conflicts: [%{path: "index.md", code: :already_exists}]}} =
             Archive.write_directory(root, [{"index.md", "replacement"}])

    assert File.read!(Elixir.Path.join(root, "index.md")) == elem(hd(@entries), 1)
  end

  @tag :tmp_dir
  test "refuses directory symlinks even when their names otherwise look valid", %{tmp_dir: temp} do
    root = Elixir.Path.join(temp, "bundle")
    external = Elixir.Path.join(temp, "outside")
    File.mkdir!(root)
    File.mkdir!(external)
    File.ln_s!(external, Elixir.Path.join(root, "linked"))

    assert {:error, [%{code: :unsupported_file_type, path: "linked"}]} =
             Archive.read_directory(root)

    assert {:error, [%{code: :unsupported_file_type, path: "linked"}]} =
             Archive.write_directory(root, [{"linked/out.md", "bad"}])

    refute File.exists?(Elixir.Path.join(external, "out.md"))
  end
end
