defmodule GSMLG.Web.FileControllerTest do
  use GSMLG.Web.ConnCase

  defmodule S3Stub do
    import Plug.Conn

    def init(owner), do: owner

    def call(%{method: "GET", request_path: "/controller-test/" <> key} = conn, owner) do
      range = get_req_header(conn, "range")
      send(owner, {:s3_get, key, range})
      serve(conn, Path.basename(key), range)
    end

    def call(conn, _owner), do: send_resp(conn, 404, "")

    defp serve(conn, "test-uuid.jpg", []),
      do: send_resp(conn, 200, String.duplicate("0123456789abcdef", 64))

    defp serve(conn, "test-uuid_thumb.webp", []),
      do: send_resp(conn, 200, String.duplicate("abcdefgh", 64))

    defp serve(conn, "test-uuid.jpg", ["bytes=4-7"]), do: partial(conn, "bytes 4-7/1024", "4567")

    defp serve(conn, "test-uuid_thumb.webp", ["bytes=509-511"]),
      do: partial(conn, "bytes 509-511/512", "fgh")

    defp serve(conn, "large.bin", ["bytes=5368709116-5368709119"]),
      do: partial(conn, "bytes 5368709116-5368709119/5368709120", "tail")

    defp serve(conn, "ignore-range.jpg", _), do: send_resp(conn, 200, String.duplicate("x", 1024))
    defp serve(conn, "wrong-range.jpg", _), do: partial(conn, "bytes 0-3/1024", "abcd")
    defp serve(conn, "wrong-length.jpg", _), do: partial(conn, "bytes 4-7/1024", "abc")
    defp serve(conn, _, _), do: send_resp(conn, 400, "Unexpected object or range")

    defp partial(conn, range, data) do
      conn |> put_resp_header("content-range", range) |> send_resp(206, data)
    end
  end

  alias GSMLG.Storage.{StorageFile, TestCatalogClient}

  defmodule SwitchingCatalogClient do
    alias GSMLG.Storage.TestCatalogClient

    def get_object(backend, key) do
      result = TestCatalogClient.get_object(backend, key)
      Application.put_env(:gsmlg_storage, :s3_bucket, "other-bucket")
      result
    end
  end

  setup do
    TestCatalogClient.setup!()
    keys = [:s3_endpoint, :s3_bucket]
    previous = Map.new(keys, &{&1, Application.fetch_env(:gsmlg_storage, &1)})
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, {_, port}} = :inet.sockname(socket)
    :gen_tcp.close(socket)
    start_supervised!({Gaoxy.HTTP, plug: {S3Stub, self()}, port: port})
    Application.put_env(:gsmlg_storage, :s3_endpoint, "http://127.0.0.1:#{port}")
    Application.put_env(:gsmlg_storage, :s3_bucket, "controller-test")

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:gsmlg_storage, key, value)
        {key, :error} -> Application.delete_env(:gsmlg_storage, key)
      end)
    end)

    :ok
  end

  @valid_attrs %{
    tenant: "test",
    type: "attachment",
    filename: "test.jpg",
    s3_key: "test/attachment/2026/03/test-uuid.jpg",
    content_type: "image/jpeg",
    size: 1024,
    checksum: "abc123def456",
    metadata: %{},
    variants: %{
      "thumb" => %{
        "s3_key" => "test/attachment/2026/03/test-uuid_thumb.webp",
        "size" => 512,
        "content_type" => "image/webp"
      }
    },
    status: "active",
    uploaded_by: "test"
  }

  defp insert_file(attrs \\ %{}) do
    %StorageFile{}
    |> StorageFile.changeset(Map.merge(@valid_attrs, attrs))
    |> TestCatalogClient.insert_file!()
  end

  describe "GET /files/:id" do
    test "returns 404 for non-existent file", %{conn: conn} do
      conn = get(conn, "/files/#{Ecto.UUID.generate()}")
      assert response(conn, 404) =~ "Not Found"
    end

    test "returns 404 for invalid UUID", %{conn: conn} do
      conn = get(conn, "/files/not-a-uuid")
      assert response(conn, 404) =~ "Not Found"
    end

    test "returns 404 for deleted file", %{conn: conn} do
      file = insert_file(%{status: "deleted"})
      conn = get(conn, "/files/#{file.id}")
      assert response(conn, 404) =~ "Not Found"
    end

    test "returns 404 for processing file", %{conn: conn} do
      file = insert_file(%{status: "processing"})
      conn = get(conn, "/files/#{file.id}")
      assert response(conn, 404) =~ "Not Found"
    end
  end

  describe "GET /files/:id/v/:variant" do
    test "returns 404 for non-existent file", %{conn: conn} do
      conn = get(conn, "/files/#{Ecto.UUID.generate()}/v/thumb")
      assert response(conn, 404) =~ "Not Found"
    end

    test "returns 404 for non-existent variant", %{conn: conn} do
      file = insert_file(%{variants: %{}})

      conn = get(conn, "/files/#{file.id}/v/nonexistent")
      assert response(conn, 404) =~ "Not Found"
    end

    test "returns 404 for file with nil variants", %{conn: conn} do
      file = insert_file(%{variants: nil})

      conn = get(conn, "/files/#{file.id}/v/thumb")
      assert response(conn, 404) =~ "Not Found"
    end
  end

  test "keeps manifest and original bytes on the captured bucket during configuration changes", %{
    conn: conn
  } do
    file = insert_file()
    Application.put_env(:gsmlg_storage, :catalog_s3_client, SwitchingCatalogClient)
    conn = get(conn, "/files/#{file.id}")
    assert response(conn, 200) == String.duplicate("0123456789abcdef", 64)
    assert conn.state == :chunked
    assert get_resp_header(conn, "content-length") == ["1024"]
    key = file.s3_key
    assert_received {:s3_get, ^key, []}
    assert Application.get_env(:gsmlg_storage, :s3_bucket) == "other-bucket"
  end

  test "keeps variant bytes on the manifest's captured bucket during configuration changes", %{
    conn: conn
  } do
    file = insert_file()
    Application.put_env(:gsmlg_storage, :catalog_s3_client, SwitchingCatalogClient)
    conn = get(conn, "/files/#{file.id}/v/thumb")
    assert response(conn, 200) == String.duplicate("abcdefgh", 64)
    assert conn.state == :chunked
    assert get_resp_header(conn, "content-length") == ["512"]
    key = file.variants["thumb"]["s3_key"]
    assert_received {:s3_get, ^key, []}
    assert Application.get_env(:gsmlg_storage, :s3_bucket) == "other-bucket"
  end

  test "HEAD returns manifest headers without fetching file data", %{conn: conn} do
    file = insert_file()
    conn = conn |> put_req_header("range", "bytes=4-7") |> head("/files/#{file.id}")

    assert response(conn, 200) == ""
    assert get_resp_header(conn, "content-length") == ["1024"]
    assert get_resp_header(conn, "etag") == [~s("#{file.checksum}")]
    assert get_resp_header(conn, "accept-ranges") == ["bytes"]
    refute_received {:s3_get, _, _}
  end

  describe "S3 range downloads" do
    test "forwards a range when If-Range matches the manifest ETag", %{conn: conn} do
      file = insert_file()

      conn =
        conn
        |> put_req_header("if-range", ~s("#{file.checksum}"))
        |> put_req_header("range", "bytes=4-7")
        |> get("/files/#{file.id}")

      assert response(conn, 206) == "4567"
      assert conn.state == :chunked
      assert get_resp_header(conn, "content-range") == ["bytes 4-7/1024"]
      assert get_resp_header(conn, "content-length") == ["4"]
      key = file.s3_key
      assert_received {:s3_get, ^key, ["bytes=4-7"]}
    end

    test "normalizes suffix ranges against the variant size and uses the variant key", %{
      conn: conn
    } do
      file = insert_file()
      conn = conn |> put_req_header("range", "bytes=-3") |> get("/files/#{file.id}/v/thumb")

      assert response(conn, 206) == "fgh"
      assert conn.state == :chunked
      assert get_resp_header(conn, "content-range") == ["bytes 509-511/512"]
      assert get_resp_header(conn, "content-length") == ["3"]
      key = file.variants["thumb"]["s3_key"]
      assert_received {:s3_get, ^key, ["bytes=509-511"]}
    end

    test "requests only the last four bytes of a 5 GiB object", %{conn: conn} do
      file = insert_file(%{s3_key: "test/large.bin", size: 5 * 1024 * 1024 * 1024})
      conn = conn |> put_req_header("range", "bytes=5368709116-") |> get("/files/#{file.id}")

      assert response(conn, 206) == "tail"
      assert get_resp_header(conn, "content-range") == ["bytes 5368709116-5368709119/5368709120"]
      assert_received {:s3_get, "test/large.bin", ["bytes=5368709116-5368709119"]}
      refute_received {:s3_get, _, _}
    end

    test "falls back to the entire object when If-Range is stale", %{conn: conn} do
      file = insert_file()

      conn =
        conn
        |> put_req_header("if-range", ~s("stale"))
        |> put_req_header("range", "bytes=4-7")
        |> get("/files/#{file.id}")

      assert response(conn, 200) == String.duplicate("0123456789abcdef", 64)
      assert get_resp_header(conn, "content-range") == []
      assert_received {:s3_get, _, []}
      refute_received {:s3_get, _, _}
    end

    test "rejects invalid or unsatisfiable ranges without a data GET", %{conn: conn} do
      file = insert_file()

      for range <- ["bytes=1024-", "bytes=5-2", "bytes=0-1,4-5"] do
        result = conn |> put_req_header("range", range) |> get("/files/#{file.id}")
        assert result.status == 416
        assert get_resp_header(result, "content-range") == ["bytes */1024"]
      end

      refute_received {:s3_get, _, _}
    end

    test "rejects ignored ranges, different offsets and mismatched lengths before streaming", %{
      conn: conn
    } do
      for name <- ["ignore-range.jpg", "wrong-range.jpg", "wrong-length.jpg"] do
        file = insert_file(%{s3_key: "test/#{name}"})
        result = conn |> put_req_header("range", "bytes=4-7") |> get("/files/#{file.id}")
        assert result.status == 502, "expected 502 for #{name}, got #{result.status}"
        assert get_resp_header(result, "content-range") == []
        key = file.s3_key
        assert_received {:s3_get, ^key, ["bytes=4-7"]}
      end
    end
  end

  describe "ETag / 304 handling" do
    test "returns 304 when If-None-Match matches checksum", %{conn: conn} do
      file = insert_file()

      conn =
        conn
        |> put_req_header("if-none-match", ~s("#{file.checksum}"))
        |> get("/files/#{file.id}")

      assert conn.status == 304
      assert get_resp_header(conn, "etag") == [~s("#{file.checksum}")]
      assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
      refute_received {:s3_get, _, _}
    end

    test "variants revalidate with their own checksum, independent of the original", %{conn: conn} do
      variants = put_in(@valid_attrs.variants, ["thumb", "checksum"], "variant-checksum")
      file = insert_file(%{variants: variants})
      path = "/files/#{file.id}/v/thumb"

      fresh = conn |> put_req_header("if-none-match", ~s("#{file.checksum}")) |> get(path)
      assert response(fresh, 200) == String.duplicate("abcdefgh", 64)
      assert get_resp_header(fresh, "etag") == [~s("variant-checksum")]
      assert get_resp_header(fresh, "cache-control") == ["public, no-cache"]
      assert_received {:s3_get, _, []}

      cached = conn |> put_req_header("if-none-match", ~s("variant-checksum")) |> get(path)
      assert cached.status == 304
      assert get_resp_header(cached, "etag") == [~s("variant-checksum")]
      assert get_resp_header(cached, "cache-control") == ["public, no-cache"]
      refute_received {:s3_get, _, _}
    end

    test "a legacy variant without a checksum never borrows the original's ETag", %{conn: conn} do
      file = insert_file()

      conn =
        conn
        |> put_req_header("if-none-match", ~s("#{file.checksum}"))
        |> head("/files/#{file.id}/v/thumb")

      assert response(conn, 200) == ""
      assert get_resp_header(conn, "etag") == []
      refute_received {:s3_get, _, _}
    end

    test "does not return 304 when If-None-Match does not match", %{conn: conn} do
      file = insert_file()

      conn =
        conn
        |> put_req_header("if-none-match", ~s("wrong-checksum"))
        |> get("/files/#{file.id}")

      assert response(conn, 200) == String.duplicate("0123456789abcdef", 64)
      refute conn.status == 304
    end
  end
end
