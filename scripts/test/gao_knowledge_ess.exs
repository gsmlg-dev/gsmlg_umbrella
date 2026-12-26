ExUnit.start()

defmodule GSMLG.Storage.EmbeddedESSContractTest do
  use ExUnit.Case, async: false

  alias ExStorageService.{IAM, Storage.Versioning}
  alias ExStorageService.Metadata.{FilesystemNamespace, ListIndex}
  alias ExStorageService.Metadata.Backend.Concord, as: MetadataBackend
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

    endpoint = listener_endpoint(host)

    assert {:ok, %{id: policy}} =
             IAM.Policy.create_policy("contract-storage", IAM.Policy.full_access_statements())

    client = signed_client("contract-client", policy, endpoint)
    peer = signed_client("contract-peer", policy, endpoint)
    %{client: client, peer: peer, host: host}
  end

  setup %{client: client, peer: peer, host: host} do
    endpoint = listener_endpoint(host)
    client = %{client | endpoint: endpoint}
    peer = %{peer | endpoint: endpoint}
    bucket = "embedded-ess-#{System.unique_integer([:positive])}"
    assert {:ok, _} = S3.call(client, "CreateBucket", %{"Bucket" => bucket})
    assert {:ok, backend} = ESS.capture("contract-backend", bucket)
    %{backend: backend, bucket: bucket, client: client, peer: peer}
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

  test "staged publication binds verified bytes and preserves destination metadata", ctx do
    %{backend: backend, bucket: bucket, client: client} = ctx
    assert {:ok, generation} = ESS.generation(backend)
    assert {:ok, _} = S3.put_object(client, bucket, "stage", "staged bytes")
    assert {:ok, staged} = ESS.head(backend, "stage")

    assert {:ok, _} =
             S3.put_object(client, bucket, "destination", "before", %{
               "ContentType" => "text/markdown",
               "CacheControl" => "max-age=120",
               "Metadata" => %{"label" => "portable"}
             })

    assert {:ok, destination} = ESS.head(backend, "destination")
    target = ESS.prepare_replace(destination, <<>>, operation_id(bucket, "publish"))
    assert {:ok, operation} = ESS.prepare_publish(staged, target)

    # Reusing the immutable content must not select a later version of the staging key.
    assert {:ok, _} = S3.put_object(client, bucket, "stage", "other bytes")
    assert {:ok, receipt} = ESS.commit(backend, operation)
    assert {:ok, ^receipt} = ESS.commit(backend, operation)
    assert {:ok, ^receipt} = ESS.resolve_operation(backend, operation.operation_id)

    assert {:ok, %{bytes: "staged bytes", metadata: metadata, content_type: content_type}} =
             ESS.read(backend, "destination")

    assert metadata == %{"label" => "portable"}
    assert content_type == "text/markdown"
    assert {:ok, %{headers: headers}} = S3.head_object(client, bucket, "destination")
    assert {"cache-control", "max-age=120"} in headers

    stale = %{operation | operation_id: operation_id(bucket, "stale-publish")}
    assert {:error, :revision_conflict} = ESS.commit(backend, stale)

    create =
      ESS.prepare_create(
        backend,
        generation,
        "created",
        <<>>,
        "application/octet-stream",
        operation_id(bucket, "create-publish")
      )

    assert {:ok, create} = ESS.prepare_publish(staged, create)
    assert {:ok, _} = ESS.commit(backend, create)
    assert {:ok, %{bytes: "staged bytes"}} = ESS.read(backend, "created")

    assert {:ok, _} = S3.put_object(client, bucket, "destination", "new head")
    assert {:ok, ^receipt} = ESS.commit(backend, operation)
    assert {:ok, %{bytes: "new head"}} = ESS.read(backend, "destination")
  end

  test "staged publication rejects incorrect sizes, digests and storage scope", ctx do
    %{backend: backend, bucket: bucket, client: client} = ctx
    assert {:ok, generation} = ESS.generation(backend)
    assert {:ok, _} = S3.put_object(client, bucket, "stage", "staged bytes")
    assert {:ok, staged} = ESS.head(backend, "stage")

    target =
      ESS.prepare_create(
        backend,
        generation,
        "destination",
        <<>>,
        "application/octet-stream",
        operation_id(bucket, "invalid-source")
      )

    assert {:ok, wrong_size} = ESS.prepare_publish(%{staged | size: staged.size + 1}, target)
    assert {:error, :blob_size_mismatch} = ESS.commit(backend, wrong_size)

    assert {:ok, wrong_digest} =
             ESS.prepare_publish(%{staged | digest: String.duplicate("0", 64)}, target)

    assert {:error, :blob_not_found} = ESS.commit(backend, wrong_digest)

    assert {:error, :invalid_source_digest} =
             ESS.prepare_publish(%{staged | digest: String.duplicate("x", 64)}, target)

    assert {:error, :invalid_source} =
             ESS.prepare_publish(%{staged | bucket_generation: "another-generation"}, target)

    assert {:error, :invalid_source} =
             ESS.prepare_publish(%{staged | backend_id: "another-backend"}, target)

    assert {:error, :not_found} = ESS.head(backend, "destination")
  end

  test "conditional deletion retains its receipt after recreation and rejects stale heads", ctx do
    %{backend: backend, bucket: bucket, client: client} = ctx
    assert {:ok, _} = S3.put_object(client, bucket, "deleted", "same bytes")
    assert {:ok, original} = ESS.head(backend, "deleted")
    operation = ESS.prepare_delete(original, operation_id(bucket, "delete"))
    stale = ESS.prepare_replace(original, "stale bytes", operation_id(bucket, "stale-edit"))
    assert {:ok, receipt} = ESS.commit(backend, operation)
    assert {:error, :not_found} = ESS.head(backend, "deleted")
    assert {:ok, ^receipt} = ESS.commit(backend, operation)

    assert {:ok, _} = S3.put_object(client, bucket, "deleted", "same bytes")
    assert {:ok, recreated} = ESS.head(backend, "deleted")
    refute original.head_revision == recreated.head_revision
    assert {:ok, ^receipt} = ESS.resolve_operation(backend, operation.operation_id)
    assert {:ok, ^receipt} = ESS.commit(backend, operation)
    assert {:ok, ^recreated} = ESS.head(backend, "deleted")
    assert {:error, :revision_conflict} = ESS.commit(backend, stale)

    competing = %{operation | operation_id: operation_id(bucket, "stale-delete")}
    assert {:error, :revision_conflict} = ESS.commit(backend, competing)

    assert {:error, :operation_id_conflict} =
             ESS.commit(backend, %{operation | key: "other-destination"})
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

  test "PUT, COPY, multipart completion and host writes reject either side of a file conflict",
       %{client: client, backend: backend, bucket: bucket} do
    assert :ok = FilesystemNamespace.enable(bucket)
    assert {:ok, _} = S3.put_object(client, bucket, "copy-source", "unchanged")
    assert {:ok, source} = ESS.head(backend, "copy-source")
    assert {:ok, generation} = ESS.generation(backend)

    for {occupied, target} <- [{"parent", "parent/child"}, {"reverse/child", "reverse"}] do
      # Start and stage the multipart write before the conflicting head exists.
      assert {:ok, %{"UploadId" => upload}} = S3.create_multipart_upload(client, bucket, target)
      assert {:ok, part} = S3.upload_part(client, bucket, target, upload, 1, "parts")
      etag = part["ETag"] || List.keyfind(part[:headers], "etag", 0) |> elem(1)
      assert {:error, :not_found} = ESS.head(backend, target)
      assert {:ok, _} = S3.put_object(client, bucket, occupied, "occupant")

      assert_namespace_conflict(S3.put_object(client, bucket, target, "overwrite"))

      assert_namespace_conflict(
        S3.copy_object(client, bucket, target, %{
          "CopySource" => %{"Bucket" => bucket, "Key" => "copy-source"}
        })
      )

      assert_namespace_conflict(
        S3.complete_multipart_upload(client, bucket, target, upload, [{1, etag}])
      )

      assert {:ok, _} = S3.abort_multipart_upload(client, bucket, target, upload)

      operation =
        ESS.prepare_create(backend, generation, target, "internal", "text/plain", target)

      assert {:error, {:filesystem_namespace_conflicts, [_ | _]}} =
               ESS.commit(backend, operation)

      assert {:ok, publication} =
               ESS.prepare_publish(source, %{operation | operation_id: "publish-" <> target})

      assert {:error, {:filesystem_namespace_conflicts, [_ | _]}} =
               ESS.commit(backend, publication)

      assert {:error, {:filesystem_namespace_conflicts, [_ | _]}} =
               ESS.copy(backend, source, target)

      assert {:error, :not_found} = ESS.head(backend, target)
      assert {:ok, %{body: "occupant"}} = S3.get_object(client, bucket, occupied)
    end

    for key <- ~w(a.md a/image.png siblings/a siblings/ab/c index.md index/foo.md) do
      assert {:ok, _} = S3.put_object(client, bucket, key, "compatible")
    end

    assert_namespace_conflict(S3.put_object(client, bucket, "index.md/foo.md", "conflict"))
    assert {:ok, _} = S3.put_object(client, bucket, "Café/one", "1")
    assert_namespace_conflict(S3.put_object(client, bucket, "Café/two", "2"))
    assert {:error, :not_found} = ESS.head(backend, "Café/two")
  end

  test "independent signed clients racing an ancestor and descendant publish exactly one head",
       %{client: client, peer: peer, backend: backend, bucket: bucket} do
    assert :ok = FilesystemNamespace.enable(bucket)

    for attempt <- 1..16 do
      parent = self()
      ancestor = "race-#{attempt}"
      descendant = ancestor <> "/child"

      writers =
        for {signer, path} <- [{client, ancestor}, {peer, descendant}] do
          Task.async(fn ->
            send(parent, {:ready, self()})

            receive do
              :publish -> {path, S3.put_object(signer, bucket, path, path)}
            end
          end)
        end

      for %{pid: pid} <- writers, do: assert_receive({:ready, ^pid}, 5_000)
      for %{pid: pid} <- writers, do: send(pid, :publish)
      outcomes = Task.await_many(writers, 30_000)
      assert [{winner, {:ok, _}}] = Enum.filter(outcomes, &match?({_, {:ok, _}}, &1))
      assert [{loser, rejected}] = Enum.reject(outcomes, &match?({_, {:ok, _}}, &1))
      assert_namespace_conflict(rejected)
      assert {:ok, %{bytes: ^winner}} = ESS.read(backend, winner)
      assert {:error, :not_found} = ESS.head(backend, loser)
      assert {:ok, %{keys: [^winner]}} = ESS.list_page(backend, ancestor)
    end
  end

  test "a delete marker can be removed only if the historical head fits the namespace",
       %{client: client, backend: backend, bucket: bucket} do
    assert :ok = FilesystemNamespace.enable(bucket)
    assert :ok = Versioning.set_versioning(bucket, :enabled)
    assert {:ok, _} = S3.put_object(client, bucket, "knowledge", "retained")
    assert {:ok, %{version_id: historical}} = ESS.head(backend, "knowledge")
    assert {:ok, %{headers: headers}} = S3.delete_object(client, bucket, "knowledge")
    assert {"x-amz-version-id", marker} = List.keyfind(headers, "x-amz-version-id", 0)
    assert marker != historical
    assert {:ok, _} = S3.put_object(client, bucket, "knowledge/child", "visible")

    assert_namespace_conflict(
      S3.delete_object(client, bucket, "knowledge", %{"VersionId" => marker})
    )

    assert {:error, :not_found} = ESS.head(backend, "knowledge")
    assert {:ok, %{bytes: "visible"}} = ESS.read(backend, "knowledge/child")
    assert {:ok, _} = S3.delete_object(client, bucket, "knowledge/child")
    assert {:ok, _} = S3.delete_object(client, bucket, "knowledge", %{"VersionId" => marker})
    assert {:ok, %{bytes: "retained", version_id: ^historical}} = ESS.read(backend, "knowledge")
  end

  test "activation fences an incompatible bucket, survives recreation, and rejects markers",
       %{client: client, backend: backend, bucket: bucket} do
    # The ordinary S3 bucket supports flat keys until explicitly opted in.
    for key <- ~w(knowledge knowledge/doc.md directory/) do
      assert {:ok, _} = S3.put_object(client, bucket, key, "retained value")
    end

    assert {:ok, :disabled} = FilesystemNamespace.status(bucket)
    assert :ignore = Host.prepare_namespaces([{bucket, []}])

    assert {:error, {:filesystem_namespace_conflicts, diagnostics}} =
             FilesystemNamespace.validate(bucket)

    assert length(diagnostics) >= 2
    assert {:ok, %{state: :pending}} = FilesystemNamespace.status(bucket)
    assert {:error, %{http_status: status}} = S3.put_object(client, bucket, "new", "fenced")
    assert status in 400..499
    assert {:ok, %{bytes: "retained value"}} = ESS.read(backend, "directory/")

    for key <- ~w(knowledge directory/) do
      assert {:ok, _} = S3.delete_object(client, bucket, key)
    end

    assert :ok = FilesystemNamespace.validate(bucket)
    assert :ok = FilesystemNamespace.enable(bucket)
    assert_namespace_conflict(S3.put_object(client, bucket, "knowledge", "ancestor"))

    for payload <- ["", "bytes"] do
      assert_namespace_conflict(S3.put_object(client, bucket, "directory/", payload))
    end

    assert {:error, :not_found} = ESS.head(backend, "directory/")
    assert {:ok, _} = S3.delete_object(client, bucket, "knowledge/doc.md")
    assert {:ok, _} = S3.call(client, "DeleteBucket", %{"Bucket" => bucket})
    assert {:ok, _} = S3.call(client, "CreateBucket", %{"Bucket" => bucket})
    assert {:ok, %{state: :active}} = FilesystemNamespace.status(bucket)
    assert {:ok, _} = S3.put_object(client, bucket, "knowledge/doc.md", "recreated")
    assert_namespace_conflict(S3.put_object(client, bucket, "knowledge", "ancestor"))
  end

  test "host startup leaves an unready listing index recoverable", ctx do
    %{backend: backend, bucket: bucket, client: client} = ctx
    assert {:ok, generation} = ESS.generation(backend)
    root_key = ListIndex.root_key(bucket, generation)
    assert {:ok, %{value: root}} = MetadataBackend.get(root_key)

    assert :ok = MetadataBackend.delete(root_key)

    assert {:error, {:namespace_setup_failed, ^bucket, :listing_index_migration_required}} =
             Host.prepare_namespaces([{bucket, ["knowledge"]}])

    assert {:ok, :disabled} = FilesystemNamespace.status(bucket)
    assert :ok = MetadataBackend.put(root_key, %{root | state: :building})

    assert {:error, {:namespace_setup_failed, ^bucket, :listing_index_unavailable}} =
             Host.prepare_namespaces([{bucket, ["knowledge"]}])

    assert {:ok, :disabled} = FilesystemNamespace.status(bucket)
    assert :ok = MetadataBackend.put(root_key, root)
    assert :ignore = Host.prepare_namespaces([{bucket, ["knowledge"]}])

    assert {:ok, %{state: :active, directories: ["knowledge"]}} =
             FilesystemNamespace.status(bucket)

    assert {:ok, _} = S3.put_object(client, bucket, "knowledge/note.md", "recovered")
    assert {:ok, %{bytes: "recovered"}} = ESS.read(backend, "knowledge/note.md")
    assert_namespace_conflict(S3.put_object(client, bucket, "knowledge", "ancestor"))
  end

  test "host startup rejects directory reservations that ESS could not fence", %{bucket: bucket} do
    for directories <- [["CON"], ["Docs", "docs"]] do
      assert {:error,
              {:namespace_setup_failed, ^bucket, {:filesystem_namespace_conflicts, [_ | _]}}} =
               Host.prepare_namespaces([{bucket, directories}])

      assert {:ok, :disabled} = FilesystemNamespace.status(bucket)
    end
  end

  test "policy, reserved prefix, bytes and IAM survive restarting ESS and Concord",
       %{client: client, host: host, bucket: bucket} do
    assert :ok = FilesystemNamespace.enable(bucket, directories: ["root/knowledge"])
    assert_namespace_conflict(S3.put_object(client, bucket, "root", "ancestor"))
    assert {:ok, _} = S3.put_object(client, bucket, "root/knowledge/doc.md", "retained")

    listener = {Gaoxy.HTTP, :http}
    engine = {ExStorageService, :default}
    assert :ok = Supervisor.terminate_child(host, listener)
    assert :ok = Supervisor.terminate_child(host, engine)

    for app <- [:ex_storage_service_s3, :ex_storage_service, :concord] do
      assert :ok = Application.stop(app)
    end

    assert {:ok, _} = Application.ensure_all_started(:ex_storage_service_s3)
    assert {:ok, _} = Supervisor.restart_child(host, engine)
    assert {:ok, _} = Supervisor.restart_child(host, listener)
    client = %{client | endpoint: listener_endpoint(host)}

    assert {:ok, %{state: :active, directories: ["root/knowledge"]}} =
             FilesystemNamespace.status(bucket)

    assert {:ok, %{body: "retained"}} = S3.get_object(client, bucket, "root/knowledge/doc.md")
    assert_namespace_conflict(S3.put_object(client, bucket, "root/knowledge", "ancestor"))
  end

  defp assert_namespace_conflict(result) do
    assert {:error,
            %{
              http_status: 409,
              code: "ConditionalRequestConflict",
              details: %{
                service_message: "The object conflicts with the bucket filesystem namespace."
              }
            }} = result
  end

  defp listener_endpoint(host) do
    assert {{Gaoxy.HTTP, :http}, listener, _, _} =
             List.keyfind(Supervisor.which_children(host), {Gaoxy.HTTP, :http}, 0)

    %{local: {:ok, {_, port}}} = Gaoxy.info(listener, :http)
    "http://127.0.0.1:#{port}"
  end

  defp signed_client(name, policy, endpoint) do
    assert {:ok, %{id: user}} = IAM.User.create_user(name)
    assert :ok = IAM.Policy.attach_policy(user, policy)
    assert {:ok, key} = IAM.AccessKey.create_access_key(user)

    assert {:ok, client} =
             S3.new(
               endpoint: endpoint,
               region: "us-east-1",
               access_key_id: key.access_key_id,
               secret_access_key: key.secret_access_key
             )

    client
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
