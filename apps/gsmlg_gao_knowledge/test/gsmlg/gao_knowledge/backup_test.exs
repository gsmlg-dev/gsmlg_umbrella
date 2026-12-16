defmodule GSMLG.GaoKnowledge.BackupTest do
  use ExUnit.Case, async: true

  alias GSMLG.GaoKnowledge.Backup.Manifest
  alias GSMLG.Storage.BackupStore

  @empty %{
    "path" => "index.md",
    "size" => 0,
    "sha256" => BackupStore.digest(""),
    "blocks" => [],
    "content_type" => "text/markdown",
    "metadata" => %{"key" => "value"},
    "attributes" => %{
      "system_headers" => [["cache-control", "private"]],
      "tags" => %{"tag" => "x"}
    }
  }

  test "the manifest preserves names, metadata and tags and rejects a malformed header or block list" do
    asset = %{@empty | "path" => "index/字 %.txt"}
    assert {:ok, bytes} = Manifest.encode("library", [@empty, asset])

    assert {:ok, %{"format" => "gao-knowledge-s3-v1", "files" => [@empty, ^asset]}} =
             Manifest.decode(bytes)

    assert %{attributes: %{system_headers: [{"cache-control", "private"}], tags: %{"tag" => "x"}}} =
             Manifest.properties(asset)

    for invalid <- [
          %{"blocks" => ["wrong"]},
          %{"size" => 1},
          %{"sha256" => String.duplicate("G", 64)},
          %{"content_type" => "text/plain\r\nother: x"},
          %{"metadata" => %{"test" => ["nested"]}},
          %{"attributes" => %{"system_headers" => [["other", "value"]]}},
          %{"attributes" => %{"system_headers" => [["cache-control", "value", "more"]]}},
          %{"attributes" => %{"unknown" => "x"}},
          %{"attributes" => %{"tags" => %{"aws:reserved" => "bad"}}},
          %{"extra" => false}
        ] do
      assert {:error, :invalid_backup_manifest} =
               Manifest.encode("library", [Map.merge(@empty, invalid)])
    end
  end

  test "restore inputs are restricted to the exact format and visible portable namespace" do
    assert {:ok, bytes} = Manifest.encode("library", [@empty])
    manifest = Jason.decode!(bytes)

    for path <- [
          "../out",
          ".dot",
          "test/.staging/x",
          "Index.md",
          "index.md/test",
          "index.md",
          "CON",
          "/absolute",
          nil
        ] do
      invalid = Map.put(manifest, "files", [@empty, %{@empty | "path" => path}])
      assert {:error, :invalid_backup_manifest} = Manifest.decode(Jason.encode!(invalid))
    end

    for field <- [
          %{"bundle" => ""},
          %{"bundle" => "../escape"},
          %{"format" => "unknown"},
          %{"unknown" => "field"},
          %{"created_at" => "bad"}
        ] do
      assert {:error, :invalid_backup_manifest} =
               Manifest.decode(Jason.encode!(Map.merge(manifest, field)))
    end

    assert {:error, :invalid_backup_manifest} = Manifest.decode("{")
  end

  test "the backup target is opt-in and cannot fall back to ordinary storage" do
    assert {:error, :backup_not_configured} = BackupStore.open(%{})
    assert {:error, :backup_not_configured} = BackupStore.open(%{backup_bucket: ""})
    assert {:error, :invalid_backup_id} = BackupStore.get(%{}, :manifest, "../path")
  end
end
