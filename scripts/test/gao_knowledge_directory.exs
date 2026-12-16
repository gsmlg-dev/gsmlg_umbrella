ExUnit.start()

defmodule GSMLG.GaoKnowledge.DirectoryPageTest do
  use ExUnit.Case, async: false

  alias ExStorageService.IAM
  alias ExStorageService.Metadata.FilesystemNamespace
  alias ExStorageServiceSdk, as: S3
  alias GSMLG.GaoKnowledge.{Bundle, Files}
  alias GSMLG.Storage.EmbeddedESS.Host

  setup_all do
    root = Path.join(System.tmp_dir!(), "gao-directory-#{Ecto.UUID.generate()}")
    metadata = Path.join(root, "metadata")
    Logger.configure(level: :warning)

    Application.put_all_env(
      concord: [
        data_dir: metadata,
        cluster_enabled: true,
        clustering: false,
        vsr: [
          group_id: :gao_directory_metadata,
          replica_id: node(),
          members: [%{id: node(), endpoint: node()}],
          storage: :file,
          bootstrap: false
        ]
      ],
      ex_storage_service: [
        data_root: root,
        blob_root: Path.join(root, "cas"),
        tmp_root: Path.join(root, "cas/tmp"),
        ra_root: Path.join(root, "ra"),
        metadata_root: metadata,
        instance_config: [auto_start: false, web_enabled: false],
        s3_auth_enabled: true,
        master_key: Base.encode64(:crypto.strong_rand_bytes(32))
      ],
      ex_storage_service_s3: [enabled: false]
    )

    on_exit(fn ->
      Enum.each([:ex_storage_service_s3, :ex_storage_service, :concord], &Application.stop/1)
      File.rm_rf!(root)
    end)

    start_supervised!(GSMLG.GaoKnowledge.DirectoryIndex)
    host = start_supervised!({Host, %{listener_ip: "127.0.0.1", listener_port: 0}})
    {_, listener, _, _} = List.keyfind(Supervisor.which_children(host), {Gaoxy.HTTP, :http}, 0)
    %{local: {:ok, {_, port}}} = Gaoxy.info(listener, :http)
    {:ok, %{id: user}} = IAM.User.create_user("directory-test")

    {:ok, %{id: policy}} =
      IAM.Policy.create_policy("directory-test", IAM.Policy.full_access_statements())

    :ok = IAM.Policy.attach_policy(user, policy)
    {:ok, key} = IAM.AccessKey.create_access_key(user)

    {:ok, client} =
      S3.new(
        endpoint: "http://127.0.0.1:#{port}",
        region: "us-east-1",
        access_key_id: key.access_key_id,
        secret_access_key: key.secret_access_key
      )

    bucket = "directory-#{Ecto.UUID.generate()}"
    :ok = FilesystemNamespace.enable(bucket, directories: ["bundle"])
    {:ok, _} = S3.call(client, "CreateBucket", %{"Bucket" => bucket})

    Application.put_env(:gsmlg_gao_knowledge, :settings, %{
      enabled: true,
      data_root: root,
      bundles: [%{id: "directory", bucket: bucket, prefix: "bundle/"}]
    })

    ordinary = for n <- 1..23, do: "file-#{String.pad_leading(to_string(n), 2, "0")}.md"
    visible = ordinary ++ ["résumé%2F.md"]
    wide = for n <- 1..250, do: "wide-#{String.pad_leading(to_string(n), 3, "0")}"

    keys =
      visible ++
        [
          "Zebra/nested/first.bin",
          "docs/guide.md",
          "docs/.draft.md",
          ".hidden.md",
          ".hidden-dir/file.md",
          "hidden-only/.keep"
        ] ++
        Enum.map(wide, &(&1 <> "/file.bin")) ++
        for(
          n <- 1..205,
          do: "big/file-#{String.pad_leading(to_string(n), 3, "0")}.bin"
        )

    Enum.each(keys, fn path ->
      # Keep the real listener's default 20 requests/second admission policy.
      Process.sleep(55)
      assert {:ok, _} = S3.put_object(client, bucket, "bundle/" <> path, "data")
    end)

    assert {:ok, _} = S3.put_object(client, bucket, "outside/ignored.md", "outside")

    %{
      bucket: bucket,
      client: client,
      files: Enum.sort(visible),
      directories: Enum.sort(["Zebra", "big", "docs"] ++ wide)
    }
  end

  test "pages direct visible children with directories counted once", %{
    files: files,
    directories: directories
  } do
    {elapsed, first_page} =
      :timer.tc(fn -> Files.directory_page("directory", "", page: 1, page_size: 10) end)

    IO.puts("directory_page: #{div(elapsed, 1_000)}ms for 253 directories and 24 files")

    assert {:ok,
            %{
              directories: first_directories,
              files: [],
              file_details: directory_details,
              total_entries: 277,
              total_pages: 28,
              page: 1,
              page_size: 10
            }} =
             first_page

    assert first_directories == Enum.take(directories, 10)
    assert directory_details == %{}

    assert {:ok,
            %{directories: last_directories, files: first, file_details: first_details, page: 26}} =
             Files.directory_page("directory", "", page: 26, page_size: 10)

    assert last_directories == Enum.drop(directories, 250)
    assert first == Enum.take(files, 7)
    assert Enum.sort(Map.keys(first_details)) == first

    assert {:ok, %{directories: [], files: second, file_details: second_details, page: 27}} =
             Files.directory_page("directory", "", page: 27, page_size: 10)

    assert second == Enum.slice(files, 7, 10)
    assert Enum.sort(Map.keys(second_details)) == second

    assert {:ok, %{directories: [], files: last, page: 28, total_pages: 28}} =
             Files.directory_page("directory", "", page: 999, page_size: 10)

    assert last == Enum.drop(files, 17)
  end

  test "supports each page size, nested directories and empty visible inventories", %{
    bucket: bucket,
    client: client
  } do
    for size <- [10, 25, 50, 100, 200] do
      assert {:ok, %{page_size: ^size, total_entries: 205} = result} =
               Files.directory_page("directory", "big", page: 999, page_size: size)

      assert result.page == result.total_pages
      assert length(result.files) == rem(204, size) + 1
      assert result.directories == []
      assert Enum.all?(result.files, &String.starts_with?(&1, "big/"))
    end

    assert {:ok,
            %{
              files: [],
              directories: [],
              file_details: details,
              page: 1,
              total_entries: 0,
              total_pages: 1
            }} =
             Files.directory_page("directory", "hidden-only", page: 999)

    assert details == %{}

    assert {:ok, %{files: ["docs/guide.md"], directories: [], total_entries: 1} = docs} =
             Files.directory_page("directory", "docs")

    assert %{"docs/guide.md" => %{size: 4, modified_at: %DateTime{} = modified}} =
             docs.file_details

    assert Map.keys(docs.file_details) == ["docs/guide.md"]

    assert {:ok, %{"Contents" => [%{"Size" => 4, "LastModified" => %DateTime{} = s3_modified}]}} =
             S3.list_objects_v2(client, bucket, %{"Prefix" => "bundle/docs/guide.md"})

    assert DateTime.compare(modified, s3_modified) == :eq
  end

  test "paginates files and directories independently before choosing the page", %{
    files: files,
    directories: directories
  } do
    assert {:ok,
            %{
              directories: [],
              files: file_page,
              file_details: details,
              total_entries: 24,
              total_pages: 3,
              page: 2,
              snapshot: snapshot
            }} =
             Files.directory_page("directory", "", kind: :files, page: 2, page_size: 10)

    assert file_page == Enum.slice(files, 10, 10)
    assert Enum.sort(Map.keys(details)) == file_page

    assert {:ok,
            %{
              directories: folder_page,
              files: [],
              file_details: folder_details,
              total_entries: 253,
              total_pages: 26,
              page: 26,
              snapshot: ^snapshot
            }} =
             Files.directory_page("directory", "", kind: :directories, page: 999, page_size: 10)

    assert folder_page == Enum.drop(directories, 250)
    assert folder_details == %{}

    for {directory, kind} <- [{"Zebra", :files}, {"big", :directories}] do
      assert {:ok,
              %{
                files: [],
                directories: [],
                file_details: empty_details,
                page: 1,
                total_entries: 0,
                total_pages: 1
              }} = Files.directory_page("directory", directory, kind: kind, page: 999)

      assert empty_details == %{}
    end
  end

  test "turning pages reuses the ordered index until a signed S3 write changes the bucket", ctx do
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:gsmlg, :gao_knowledge, :directory_built],
        fn _, _, _, pid -> send(pid, :built) end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    path = "probe/one.md"
    assert {:ok, _} = S3.put_object(ctx.client, ctx.bucket, "bundle/" <> path, "a")

    try do
      assert {:ok, %{directories: [], files: [], total_entries: 0, snapshot: snapshot}} =
               Files.directory_page("directory", "probe", kind: :directories)

      assert_received :built

      for kind <- [:all, :files] do
        assert {:ok, %{files: [^path], snapshot: ^snapshot}} =
                 Files.directory_page("directory", "probe", kind: kind, page: 2, page_size: 10)
      end

      refute_received :built
      assert {:ok, _} = S3.put_object(ctx.client, ctx.bucket, "bundle/" <> path, "b")

      assert {:ok, %{files: [^path], snapshot: next}} =
               Files.directory_page("directory", "probe", kind: :files)

      refute next == snapshot
      assert_received :built

      assert {:error, :directory_changed} =
               GSMLG.GaoKnowledge.FileActions.run("directory", snapshot, [path], :delete)

      assert {:ok, %{bytes: "b"}} = Files.download("directory", path)
    after
      assert :ok = Files.delete("directory", path)
    end
  end

  test "concurrent directory creation publishes one OKF index and protects existing content",
       ctx do
    dir = "docs/new folder"
    path = dir <> "/index.md"
    key = "bundle/" <> path

    assert {:ok, %{snapshot: snapshot}} = Files.directory_page("directory", "docs")
    assert {:error, :destination_exists} = Files.create_directory("directory", snapshot, "docs")

    try do
      results =
        for _ <- 1..2 do
          Task.async(fn -> Files.create_directory("directory", snapshot, dir) end)
        end
        |> Task.await_many()

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert [{:error, reason}] = Enum.filter(results, &match?({:error, _}, &1))
      assert reason in [:directory_changed, :revision_conflict, :destination_exists]
      assert {:ok, %{body: ""}} = S3.get_object(ctx.client, ctx.bucket, key)

      assert {:ok, %{directories: [^dir], snapshot: next}} =
               Files.directory_page("directory", "docs")

      assert {:ok, _} = S3.put_object(ctx.client, ctx.bucket, key, "authored index")
      assert {:error, :directory_changed} = Files.create_directory("directory", next, dir)
      assert {:ok, %{snapshot: latest}} = Files.directory_page("directory", "docs")
      assert {:error, :destination_exists} = Files.create_directory("directory", latest, dir)
      assert {:ok, %{body: "authored index"}} = S3.get_object(ctx.client, ctx.bucket, key)
    after
      assert :ok = Files.delete("directory", path)
    end
  end

  test "rejects invalid pagination and retains existing cursor-list behavior" do
    for options <- [[page: 0], [page: "1"], [page_size: 0], [page_size: 15], [kind: :folder]] do
      assert {:error, :invalid_pagination} = Files.directory_page("directory", "", options)
    end

    assert {:error, :invalid_path} = Files.directory_page("directory", "../escape")
    assert {:ok, %{next_cursor: cursor}} = Files.list("directory")
    assert is_binary(cursor)
    assert {:ok, %{next_cursor: _}} = Files.list("directory", "", cursor)
    assert {:ok, _} = Bundle.capture("directory")
  end
end
