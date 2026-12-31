defmodule GSMLG.Storage.ObjectOperationsTest do
  use ExUnit.Case, async: false

  alias GSMLG.Storage
  alias GSMLG.Storage.{Catalog, ContentType, S3Client, StorageFile, TestCatalogClient}

  defmodule ObjectStore do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, %{pid: pid, objects: objects}) do
      send(pid, {conn.method, conn.request_path})

      case conn.method do
        "PUT" ->
          {:ok, bytes, conn} = read_body(conn)

          if get_req_header(conn, "if-none-match") == ["*"] and
               :ets.member(objects, conn.request_path) do
            send_resp(conn, 412, "")
          else
            send(pid, {:uploaded, conn.request_path, get_req_header(conn, "content-type")})
            :ets.insert(objects, {conn.request_path, bytes})
            send_resp(conn, 200, "")
          end

        "GET" ->
          send_resp(conn, 200, :ets.lookup_element(objects, conn.request_path, 2))

        "HEAD" ->
          case :ets.lookup(objects, conn.request_path) do
            [{_, bytes}] ->
              conn
              |> put_resp_header("content-length", to_string(byte_size(bytes)))
              |> send_resp(200, "")

            [] ->
              send_resp(conn, 404, "")
          end

        "DELETE" ->
          :ets.delete(objects, conn.request_path)
          send_resp(conn, 204, "")
      end
    end
  end

  defmodule CommittedThenFailedCatalogClient do
    defdelegate get_object(backend, key), to: TestCatalogClient
    defdelegate list_objects(backend), to: TestCatalogClient
    defdelegate delete_object(backend, key), to: TestCatalogClient

    def put_object(backend, key, data, content_type) do
      attrs = JSON.decode!(data)

      if attrs["status"] == "active" do
        # Simulate a successfully persisted active manifest before its caller
        # sees a failure. Compensation must load the durable state again.
        variants = %{"thumb" => %{"s3_key" => "retained/thumb.png"}}

        :ok =
          TestCatalogClient.put_object(
            backend,
            key,
            JSON.encode!(Map.put(attrs, "variants", variants)),
            content_type
          )

        raise "commit failed after S3 write"
      else
        TestCatalogClient.put_object(backend, key, data, content_type)
      end
    end
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(GSMLG.Repo)
    TestCatalogClient.setup!()
    keys = [:s3_bucket, :s3_endpoint]
    previous = Map.new(keys, &{&1, Application.fetch_env(:gsmlg_storage, &1)})
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, {_, port}} = :inet.sockname(socket)
    :ok = :gen_tcp.close(socket)
    objects = :ets.new(:object_operation_bytes, [:set, :public])

    start_supervised!(
      {Gaoxy.HTTP, plug: {ObjectStore, %{pid: self(), objects: objects}}, port: port}
    )

    Application.put_env(:gsmlg_storage, :s3_bucket, "objects-test")
    Application.put_env(:gsmlg_storage, :s3_endpoint, "http://127.0.0.1:#{port}")

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:gsmlg_storage, key, value)
        {key, :error} -> Application.delete_env(:gsmlg_storage, key)
      end)
    end)

    %{backend_id: S3Client.current_backend_id(), objects: objects}
  end

  test "deletes an untracked exact S3 key without a SQL catalog", %{backend_id: id} do
    key = "外部上传/space + percent%.txt"
    assert {:ok, ^key} = Storage.delete_object(key, id)
    assert_receive {"DELETE", path}
    assert URI.decode(path) == "/objects-test/" <> key
    assert TestCatalogClient.count() == 0
  end

  test "creates a real empty folder marker", %{backend_id: id} do
    assert {:ok, "外部文件/empty/"} = Storage.create_object_folder("外部文件/empty", id)
    assert_receive {"PUT", path}
    assert URI.decode(path) == "/objects-test/外部文件/empty/"
  end

  test "folder creation retains existing nonempty trailing-slash objects", %{
    backend_id: id,
    objects: objects
  } do
    :ets.insert(objects, {"/objects-test/occupied/", "retain this file"})
    assert {:error, :folder_key_conflict} = Storage.create_object_folder("occupied", id)

    assert :ets.lookup(objects, "/objects-test/occupied/") == [
             {"/objects-test/occupied/", "retain this file"}
           ]
  end

  test "creating an existing empty marker is idempotent", %{backend_id: id, objects: objects} do
    :ets.insert(objects, {"/objects-test/empty/", ""})
    assert {:ok, "empty/"} = Storage.create_object_folder("empty", id)
    assert :ets.lookup(objects, "/objects-test/empty/") == [{"/objects-test/empty/", ""}]
  end

  test "one-shot stream input is consumed once and can be read back by its digest" do
    chunks =
      Stream.map(1..3, fn n ->
        send(self(), {:read, n})
        :binary.copy(<<n>>, 65_536)
      end)

    assert {:ok, file} =
             Storage.upload({:stream, "stream.bin", 3 * 65_536, chunks}, "test", "attachment")

    for n <- 1..3, do: assert_received({:read, ^n})
    refute_received {:read, _}
    assert {:ok, bytes} = Storage.stream(file)
    assert byte_size(bytes) == file.size
    assert checksum(bytes) == file.checksum
  end

  test "variant limits stop oversized originals before fetching and wide images before encoding",
       %{objects: objects} do
    :ok = Ecto.Adapters.SQL.Sandbox.mode(GSMLG.Repo, {:shared, self()})

    huge =
      file(
        filename: "huge.tif",
        s3_key: "huge.tif",
        size: 64 * 1024 * 1024 + 1,
        content_type: "image/tiff"
      )

    assert {:error, :image_too_large} = Storage.regenerate_variants(huge)
    refute_received {"GET", "/objects-test/huge.tif"}

    {:ok, wide} = Vix.Vips.Image.write_to_buffer(Vix.Vips.Operation.black!(16_385, 2), ".png")

    assert {:ok, saved} =
             await_variants(fn -> Storage.upload({"wide.png", wide}, "test", "attachment") end)

    assert_received {"GET", _}
    assert {:ok, current} = Catalog.fetch(saved.id)
    assert current.variants == %{}
    assert current.variant_skip == "decode-limit/v1/" <> checksum(wide)
    refute Storage.missing_variants?(current)
    assert Storage.missing_variants?(%{current | checksum: checksum("replacement")})
    assert :ok = await_variants(&GSMLG.Storage.CleanupWorker.run_cleanup/0)
    refute_received {"GET", _}
    assert :ets.info(objects, :size) == 1
  end

  test "automatic JPEG variants preserve extensionless TIFF and PNG originals", %{
    objects: objects
  } do
    :ok = Ecto.Adapters.SQL.Sandbox.mode(GSMLG.Repo, {:shared, self()})

    for {format, name} <- [{".tif", "scan"}, {".png", "photo.png"}] do
      {:ok, original} = Vix.Vips.Image.write_to_buffer(Vix.Vips.Operation.black!(32, 32), format)

      assert {:ok, file} =
               await_variants(fn -> Storage.upload({name, original}, "test", "attachment") end)

      assert {:ok, saved} = Catalog.fetch(file.id)
      assert saved.checksum == checksum(original)
      assert {:ok, ^original} = Storage.stream(saved)
      assert %{"medium" => medium, "thumb" => thumb} = saved.variants
      assert thumb["s3_key"] != medium["s3_key"]

      for variant <- [medium, thumb] do
        key = variant["s3_key"]
        assert key != saved.s3_key
        assert String.ends_with?(key, ".jpg")
        path = "/objects-test/" <> key
        assert_received {:uploaded, ^path, ["image/jpeg"]}
        bytes = :ets.lookup_element(objects, path, 2)
        assert {:ok, "image/jpeg"} = ContentType.detect(bytes)
        assert variant["content_type"] == "image/jpeg"
        assert variant["size"] == byte_size(bytes)
        assert variant["checksum"] == checksum(bytes)
      end
    end
  end

  test "regenerating a legacy trailing-dot key never overwrites its original or a sibling", %{
    objects: objects
  } do
    :ok = Ecto.Adapters.SQL.Sandbox.mode(GSMLG.Repo, {:shared, self()})
    {:ok, original} = Vix.Vips.Image.write_to_buffer(Vix.Vips.Operation.black!(32, 32), ".tif")
    :ets.insert(objects, {"/objects-test/managed/scan.", original})
    :ets.insert(objects, {"/objects-test/managed/scan_thumb.jpg", "keep"})

    file =
      file(
        filename: "scan",
        s3_key: "managed/scan.",
        content_type: "image/tiff",
        size: byte_size(original),
        checksum: checksum(original),
        variants: %{"custom" => %{"s3_key" => "managed/scan_thumb.jpg"}}
      )

    assert :ok = await_variants(fn -> Storage.regenerate_variants(file) end)
    assert {:ok, saved} = Catalog.fetch(file.id)
    assert {:ok, ^original} = Storage.stream(saved)
    assert {:ok, "keep"} = Storage.stream_variant(saved, "custom")
    assert %{"medium" => %{"s3_key" => "managed/scan_medium.jpg"}} = saved.variants
    refute Map.has_key?(saved.variants, "thumb")
    refute_received {"PUT", "/objects-test/managed/scan."}
    refute_received {"PUT", "/objects-test/managed/scan_thumb.jpg"}
  end

  defp checksum(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp await_variants(operation) do
    existing = Task.Supervisor.children(GSMLG.TaskSupervisor)
    result = operation.()

    for pid <- Task.Supervisor.children(GSMLG.TaskSupervisor) -- existing do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 5_000
      assert reason in [:normal, :noproc]
    end

    result
  end

  test "an exception after activation preserves the published object and durable variants", %{
    objects: objects
  } do
    Application.put_env(:gsmlg_storage, :catalog_s3_client, CommittedThenFailedCatalogClient)

    assert_raise RuntimeError, "commit failed after S3 write", fn ->
      Storage.upload({"file.txt", "text"}, "test", "attachment", variants: [])
    end

    assert {:ok, [file]} = Catalog.list()
    assert file.status == "active"
    assert file.variants == %{"thumb" => %{"s3_key" => "retained/thumb.png"}}
    assert Storage.get_active(file.id) == file
    assert :ets.lookup_element(objects, "/objects-test/" <> file.s3_key, 2) == "text"
    refute_received {"DELETE", _}
  end

  test "refuses internal manifest deletion and creation", %{backend_id: id} do
    assert {:error, :reserved_storage_key} =
             Storage.delete_object(".gsmlg-storage/objects/file.json", id)

    assert {:error, :reserved_storage_key} = Storage.create_object_folder(".gsmlg-storage", id)
    refute_receive {"DELETE", _}
    refute_receive {"PUT", _}
  end

  test "stale snapshot cannot delete, create or upload in the replacement bucket", %{
    backend_id: id
  } do
    Application.put_env(:gsmlg_storage, :s3_bucket, "replacement")
    assert {:error, :backend_changed} = Storage.delete_object("file.txt", id)
    assert {:error, :backend_changed} = Storage.create_object_folder("folder", id)

    assert {:error, :backend_changed} =
             Storage.upload({"file.txt", "text"}, "test", "attachment", backend_id: id)

    refute_receive {"DELETE", _}
    refute_receive {"PUT", _}
    assert TestCatalogClient.count() == 0
  end

  test "deletes a managed original and all variants before dropping the S3 manifest", %{
    backend_id: id
  } do
    file = file(variants: %{"thumb" => %{"s3_key" => "managed/thumb.png"}})
    assert {:ok, "managed/original.txt"} = Storage.delete_object(file.s3_key, id)
    assert_receive {"DELETE", "/objects-test/managed/thumb.png"}
    assert_receive {"DELETE", "/objects-test/managed/original.txt"}
    assert {:error, :not_found} = Catalog.fetch(file.id)
  end

  test "deleting one managed variant retains the original and other variants", %{backend_id: id} do
    file =
      file(
        variants: %{
          "thumb" => %{"s3_key" => "managed/thumb.png"},
          "medium" => %{"s3_key" => "managed/medium.png"}
        }
      )

    assert {:ok, "managed/thumb.png"} = Storage.delete_object("managed/thumb.png", id)
    assert_receive {"DELETE", "/objects-test/managed/thumb.png"}
    refute_receive {"DELETE", "/objects-test/managed/original.txt"}
    assert {:ok, %{status: "active", variants: variants}} = Catalog.fetch(file.id)
    assert variants == %{"medium" => %{"s3_key" => "managed/medium.png"}}
  end

  defp file(attrs) do
    defaults = %{
      tenant: "test",
      type: "attachment",
      filename: "file.txt",
      s3_key: "managed/original.txt",
      content_type: "text/plain",
      size: 4,
      status: "active",
      metadata: %{}
    }

    %StorageFile{}
    |> StorageFile.changeset(Map.merge(defaults, Map.new(attrs)))
    |> TestCatalogClient.insert_file!()
  end
end
