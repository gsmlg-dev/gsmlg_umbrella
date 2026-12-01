ExUnit.start()

defmodule GSMLG.Storage.EmbeddedESSContractTest do
  use ExUnit.Case, async: false

  alias ExStorageService.{IAM, Storage.Versioning}
  alias ExStorageServiceSdk, as: S3
  alias GSMLG.Storage.EmbeddedESS, as: ESS
  alias GSMLG.Storage.EmbeddedESS.Host

  setup_all do
    root =
      Path.join(
        System.tmp_dir!(),
        "gsmlg-ess-#{Base.url_encode64(:crypto.strong_rand_bytes(12))}"
      )

    File.mkdir_p!(root)

    on_exit(fn ->
      Enum.each([:ex_storage_service_s3, :ex_storage_service, :concord], &Application.stop/1)
      File.rm_rf!(root)
    end)

    configure(root)

    host = start_supervised!({Host, %{listener_ip: "127.0.0.1", listener_port: 0}})

    assert {{Gaoxy.HTTP, :http}, listener, _, _} =
             List.keyfind(Supervisor.which_children(host), {Gaoxy.HTTP, :http}, 0)

    %{local: {:ok, {_, port}}} = Gaoxy.info(listener, :http)

    assert {:ok, %{id: user}} = IAM.User.create_user("contract-client")

    assert {:ok, %{id: policy}} =
             IAM.Policy.create_policy("contract-storage", IAM.Policy.full_access_statements())

    assert :ok = IAM.Policy.attach_policy(user, policy)
    assert {:ok, key} = IAM.AccessKey.create_access_key(user)

    assert {:ok, client} =
             S3.new(
               endpoint: "http://127.0.0.1:#{port}",
               region: "us-east-1",
               access_key_id: key.access_key_id,
               secret_access_key: key.secret_access_key
             )

    %{client: client}
  end

  setup %{client: client} do
    bucket = "embedded-ess-#{System.unique_integer([:positive])}"
    assert {:ok, _} = S3.call(client, "CreateBucket", %{"Bucket" => bucket})
    assert {:ok, backend} = ESS.capture("contract-backend", bucket)
    %{backend: backend, bucket: bucket, client: client}
  end

  test "signed S3 calls use the same bucket, keys and bytes as internal reads", ctx do
    %{backend: backend, bucket: bucket, client: client} = ctx
    key = "files/first % 中文.md"
    assert :ok = Concord.Local.put("pty-contract", :retained)
    assert {:ok, :retained} = Concord.Local.get("pty-contract")
    assert {:ok, generation} = ESS.generation(backend)

    assert {:ok, _} =
             S3.put_object(client, bucket, key, "A\r\n", %{
               "ContentType" => "text/markdown",
               "Metadata" => %{"display" => "portable"}
             })

    assert {:ok, _} = S3.head_object(client, bucket, key)

    assert {:error, %{http_status: 403}} =
             S3.head_object(%{client | access_key_id: "invalid-contract-identity"}, bucket, key)

    assert {:ok, %{bytes: "A\r\n", content_type: "text/markdown", metadata: %{} = meta}} =
             ESS.read(backend, key)

    assert meta == %{"display" => "portable"}
    assert {:error, :limit_exceeded} = ESS.read(backend, key, nil, 2)
    assert {:ok, %{body: "A\r\n"}} = S3.get_object(client, bucket, key)

    copied = "files/second.md"

    assert {:ok, _} =
             S3.copy_object(client, bucket, copied, %{
               "CopySource" => %{"Bucket" => bucket, "Key" => key}
             })

    assert {:ok, %{"Contents" => [%{"Key" => ^key}, %{"Key" => ^copied}]}} =
             S3.list_objects_v2(client, bucket, %{"Prefix" => "files/"})

    assert {:ok, %{keys: [^key], next_cursor: cursor, bucket_generation: ^generation}} =
             ESS.list_page(backend, "files/", nil, 1)

    assert {:ok, %{keys: [^copied], next_cursor: nil, bucket_generation: ^generation}} =
             ESS.list_page(backend, "files/", cursor, 1)

    assert {:ok, _} = S3.delete_object(client, bucket, key)
    assert {:error, :not_found} = ESS.head(backend, key)

    assert {:ok, %{"UploadId" => upload_id}} = S3.create_multipart_upload(client, bucket, "parts")
    assert {:ok, part} = S3.upload_part(client, bucket, "parts", upload_id, 1, "part")
    etag = part["ETag"] || List.keyfind(part[:headers], "etag", 0) |> elem(1)

    assert {:ok, _} =
             S3.complete_multipart_upload(client, bucket, "parts", upload_id, [{1, etag}])

    assert {:ok, %{bytes: "part"}} = ESS.read(backend, "parts")
  end

  test "two independent conditional writers have one winner and a stable receipt", ctx do
    %{backend: backend, bucket: bucket, client: client} = ctx
    key = "race.md"

    assert {:ok, _} =
             S3.put_object(client, bucket, key, "before", %{
               "ContentType" => "text/markdown",
               "CacheControl" => "max-age=120",
               "Metadata" => %{"label" => "portable"}
             })

    assert {:ok, first} = ESS.head(backend, key)
    assert :ok = Versioning.set_versioning(bucket, :enabled)

    operations =
      Enum.map(["a", "b"], fn id -> ESS.prepare_replace(first, id, operation_id(bucket, id)) end)

    outcomes =
      operations
      |> Enum.map(fn operation ->
        Task.async(fn -> {operation, ESS.commit(backend, operation)} end)
      end)
      |> Task.await_many(30_000)

    assert [{winning_operation, {:ok, receipt}}] =
             Enum.filter(outcomes, fn {_operation, result} -> match?({:ok, _}, result) end)

    assert [{lost_operation, {:error, :revision_conflict}}] =
             Enum.filter(outcomes, fn {_operation, result} -> match?({:error, _}, result) end)

    assert {:error, :operation_pending} =
             ESS.resolve_operation(backend, lost_operation.operation_id)

    assert {:ok, winning_head} = ESS.head(backend, key)
    assert winning_head.head_revision == receipt.head_revision
    assert winning_head.version_id == receipt.version_id
    assert winning_head.content_type == "text/markdown"
    assert winning_head.metadata == %{"label" => "portable"}
    assert {:ok, %{headers: headers}} = S3.head_object(client, bucket, key)
    assert {"cache-control", "max-age=120"} in headers

    assert {:ok, _} = S3.put_object(client, bucket, key, winning_operation.bytes)
    assert {:ok, current} = ESS.head(backend, key)
    refute current.head_revision == receipt.head_revision
    assert {:ok, ^receipt} = ESS.resolve_operation(backend, winning_operation.operation_id)
    assert {:ok, ^receipt} = ESS.commit(backend, winning_operation)

    assert {:error, :operation_id_conflict} =
             ESS.commit(backend, %{winning_operation | bytes: "different bytes"})

    assert {:ok, selected} = ESS.read(backend, key, winning_head)
    assert selected.version_id == winning_head.version_id
    assert selected.bytes == winning_operation.bytes
    assert {:ok, ^current} = ESS.head(backend, key)
  end

  test "unversioned byte ABA and recreated buckets reject old revisions", ctx do
    %{backend: backend, bucket: bucket, client: client} = ctx
    key = "unversioned.md"
    assert {:ok, generation} = ESS.generation(backend)

    create =
      ESS.prepare_create(
        backend,
        generation,
        key,
        "A",
        "text/markdown",
        operation_id(bucket, "create")
      )

    assert {:ok, %{head_revision: created_revision, version_id: "null"} = receipt} =
             ESS.commit(backend, create)

    assert {:ok, %{head_revision: ^created_revision} = initial} = ESS.head(backend, key)
    stale = ESS.prepare_replace(initial, "stale edit", operation_id(bucket, "stale"))

    assert {:ok, _} = S3.put_object(client, bucket, key, "B")
    assert {:ok, _} = S3.put_object(client, bucket, key, "A")
    assert {:ok, %{version_id: "null"} = rewritten} = ESS.head(backend, key)
    assert rewritten.digest == initial.digest
    refute rewritten.head_revision == receipt.head_revision
    assert {:error, :version_unavailable} = ESS.read(backend, key, initial)
    assert {:error, :revision_conflict} = ESS.commit(backend, stale)
    assert {:ok, ^receipt} = ESS.commit(backend, create)

    duplicate =
      ESS.prepare_create(
        backend,
        generation,
        key,
        "A",
        "text/markdown",
        operation_id(bucket, "duplicate")
      )

    assert {:error, :revision_conflict} = ESS.commit(backend, duplicate)

    assert {:ok, _} = S3.delete_object(client, bucket, key)
    assert {:ok, _} = S3.call(client, "DeleteBucket", %{"Bucket" => bucket})
    assert {:ok, _} = S3.call(client, "CreateBucket", %{"Bucket" => bucket})
    assert {:ok, _} = S3.put_object(client, bucket, key, "A")
    assert {:ok, new_generation} = ESS.generation(backend)
    refute new_generation == generation
    assert {:error, :revision_conflict} = ESS.commit(backend, stale)
    assert {:error, :version_unavailable} = ESS.read(backend, key, rewritten)
    assert {:ok, ^receipt} = ESS.commit(backend, create)
  end

  test "copy is create-only and delete requires the current head revision", ctx do
    %{backend: backend, bucket: bucket, client: client} = ctx
    assert {:ok, _} = S3.put_object(client, bucket, "source", "original")
    assert {:ok, initial} = ESS.head(backend, "source")
    assert :ok = ESS.copy(backend, initial, "destination")
    assert {:error, :revision_conflict} = ESS.copy(backend, initial, "destination")

    assert {:ok, _} = S3.put_object(client, bucket, "source", "original")
    assert {:error, :revision_conflict} = ESS.delete(backend, initial)
    assert {:ok, current} = ESS.head(backend, "source")
    assert :ok = ESS.delete(backend, current)
    assert {:error, :not_found} = ESS.head(backend, "source")
    assert {:ok, %{body: "original"}} = S3.get_object(client, bucket, "destination")
  end

  test "the signed listener enforces a bucket-scoped read-only principal", ctx do
    %{bucket: bucket, client: client} = ctx
    assert {:ok, _} = S3.put_object(client, bucket, "readable", "stored")
    assert {:ok, %{id: user}} = IAM.User.create_user("contract-reader-#{bucket}")

    statements = [
      %{effect: :allow, actions: ["s3:GetObject"], resources: ["arn:aws:s3:::#{bucket}/*"]}
    ]

    assert {:ok, %{id: policy}} = IAM.Policy.create_policy("reader-#{bucket}", statements)
    assert :ok = IAM.Policy.attach_policy(user, policy)
    assert {:ok, key} = IAM.AccessKey.create_access_key(user)

    reader = %{
      client
      | access_key_id: key.access_key_id,
        secret_access_key: key.secret_access_key
    }

    assert {:ok, %{body: "stored"}} = S3.get_object(reader, bucket, "readable")
    assert {:error, %{http_status: 403}} = S3.put_object(reader, bucket, "readable", "new")

    assert {:error, %{http_status: 403}} =
             S3.get_object(reader, "unconfigured-bucket", "readable")

    assert {:ok, %{body: "stored"}} = S3.get_object(client, bucket, "readable")
  end

  defp operation_id(bucket, id), do: "#{bucket}-#{id}"

  defp configure(root) do
    metadata_root = Path.join(root, "concord")
    Logger.configure(level: :warning)

    Application.put_all_env(
      concord: [
        data_dir: metadata_root,
        cluster_enabled: true,
        clustering: false,
        vsr: [
          group_id: :embedded_ess_contract,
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
        metadata_root: metadata_root,
        instance_config: [auto_start: false, web_enabled: false],
        s3_auth_enabled: true,
        s3_region: "us-east-1",
        master_key: Base.encode64(:crypto.strong_rand_bytes(32))
      ],
      ex_storage_service_s3: [enabled: false]
    )
  end
end
