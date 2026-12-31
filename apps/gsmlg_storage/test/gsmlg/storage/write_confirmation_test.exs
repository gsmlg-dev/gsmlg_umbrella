defmodule GSMLG.Storage.WriteConfirmationTest do
  use ExUnit.Case, async: false

  alias ExStorageServiceSdk.Error
  alias GSMLG.{Repo, Storage}
  alias GSMLG.Storage.{Catalog, S3Client, StorageFile, TestCatalogClient, UploadDisk}

  @moduletag :tmp_dir
  @chunk 65_536
  @size 5_242_881

  setup %{tmp_dir: tmp_dir} do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    TestCatalogClient.setup!()

    settings = [
      s3_bucket: "write-confirmation",
      upload_staging_dir: Path.join(tmp_dir, "staging"),
      upload_reservation_dir: Path.join(tmp_dir, "reservations")
    ]

    original =
      for key <- [:s3_endpoint | Keyword.keys(settings)],
          do: {key, Application.fetch_env(:gsmlg_storage, key)}

    Application.put_all_env(gsmlg_storage: settings)

    on_exit(fn ->
      for {key, value} <- original do
        case value do
          {:ok, value} -> Application.put_env(:gsmlg_storage, key, value)
          :error -> Application.delete_env(:gsmlg_storage, key)
        end
      end
    end)
  end

  test "an accepted PUT with no response is confirmed once before publication" do
    listen(fn -> ["abc", "def"] end)
    assert {:ok, %{status: "active"} = file} = upload("abcdef")
    key = "/write-confirmation/" <> file.s3_key
    assert_received {:s3, :PUT, ^key}
    assert_received {:s3, :GET, ^key}
    refute_received {:s3, _, _}
  end

  test "a malformed successful PUT is confirmed only for a managed key" do
    listen({:malformed_put, fn -> ["abc", "def"] end})
    assert {:ok, %{status: "active"} = file} = upload("abcdef")
    key = "/write-confirmation/" <> file.s3_key
    assert_received {:s3, :PUT, ^key}
    assert_received {:s3, :GET, ^key}
    refute_received {:s3, _, _}
  end

  test "unreadable control responses require a verifiable write intent" do
    error = {:error, Error.new(:protocol, "response too large", code: :control_body_limit)}
    assert :ok = S3Client.confirm_write(error, :manifest, fn -> true end)

    assert {:error, %Error{code: :outcome_indeterminate, retryable: false}} =
             S3Client.confirm_write(error, :manifest, fn -> false end)

    assert ^error =
             S3Client.confirm_write(error, :upload_part, fn -> flunk("unexpected GET") end)
  end

  test "connection resets and server failures require proof, definite rejections do not" do
    for error <- [
          Error.new(:transport, "reset", code: :econnreset),
          Error.new(:transport, "broken pipe", code: :epipe),
          Error.new(:service, "upstream", http_status: 502)
        ] do
      assert :ok = S3Client.confirm_write({:error, error}, :manifest, fn -> true end)

      assert {:error, %Error{code: :outcome_indeterminate, retryable: false}} =
               S3Client.confirm_write({:error, error}, :manifest, fn -> false end)
    end

    denied = {:error, Error.new(:service, "denied", http_status: 403)}
    assert ^denied = S3Client.confirm_write(denied, :manifest, fn -> flunk("unexpected GET") end)
  end

  test "a 500 during multipart cleanup can follow a successful publication" do
    listen({:cleanup_error, fn -> chunks("!") end})

    assert {:ok, %{status: "active", size: @size}} =
             Storage.upload({:stream, "file.txt", @size, chunks("!")}, "tenant", "attachment")

    assert_received {:s3, :GET, _}
    refute_received {:s3, :DELETE, _}
    refute_received {:s3, :GET, _}
  end

  test "arbitrary overwrite keys cannot be confirmed by previously identical bytes", %{
    tmp_dir: dir
  } do
    listen(fn -> ["abcdef"] end)
    {:ok, backend} = S3Client.capture_backend()
    path = Path.join(dir, "file.txt")
    File.write!(path, "abcdef")

    assert {:error, %Error{code: :outcome_indeterminate}} =
             S3Client.put_file(backend, "existing", path, "text/plain")

    assert_received {:s3, :PUT, "/write-confirmation/existing"}
    refute_received {:s3, _, _}
  end

  test "unconfirmed writes retain their intent until expiry and never delete a late success" do
    for evidence <- [["abcde!"], ["abc"], ["abcdefg"], :not_found, :lost] do
      listen(fn -> evidence end)
      assert {:error, %Error{code: :outcome_indeterminate}} = upload("abcdef")
      assert [file] = TestCatalogClient.files(status: "processing")
      assert {:ok, %{status: "processing"}} = Storage.recover_upload(file)
      assert_received {:s3, :PUT, key}
      assert_received {:s3, :GET, ^key}
      refute_received {:s3, _, _}

      TestCatalogClient.mutate_manifest!(file.id, fn data ->
        put_in(data, ["metadata", "upload_expires_at"], "2020-01-01T00:00:00Z")
      end)

      assert {:ok, %{status: "deleted"}} = Storage.recover_upload(file)
      refute_received {:s3, _, _}
    end

    assert TestCatalogClient.count(status: "active") == 0
  end

  test "lost multipart completion confirms the entire streamed object without replay or abort" do
    for {last, expected} <- [{"!", :ok}, {"?", :error}] do
      listen(fn -> chunks(last) end)
      assert_multipart_confirmation(expected)
    end
  end

  for {reason, body} <- [
        missing_etag: "<CompleteMultipartUploadResult/>",
        truncated_xml: "<CompleteMultipartUploadResult><ETag>",
        xml_limit: "<" <> String.duplicate("a", 257) <> "/>",
        oversized_response: :oversized
      ] do
    test "a 200 completion with #{reason} requires byte-for-byte proof before activation" do
      for {last, expected} <- [{"!", :ok}, {"?", :error}] do
        listen({unquote(body), fn -> chunks(last) end})
        assert_multipart_confirmation(expected)
      end
    end
  end

  test "a missing object can become visible after completion without a second POST" do
    reads = :atomics.new(1, [])

    listen(fn ->
      if :atomics.add_get(reads, 1, 1) == 1, do: :not_found, else: chunks("!")
    end)

    assert_multipart_confirmation(:ok, 2)
  end

  test "a persistently absent completion stops after two probes without compensation" do
    listen(fn -> :not_found end)
    assert_multipart_confirmation(:error, 2)
  end

  defp assert_multipart_confirmation(expected, probes \\ 1) do
    result = Storage.upload({:stream, "file.txt", @size, chunks("!")}, "tenant", "attachment")

    case expected do
      :ok ->
        assert {:ok, %{status: "active", size: @size}} = result

      :error ->
        assert {:error, %Error{code: :outcome_indeterminate, retryable: false}} = result
        assert [%{size: @size}] = TestCatalogClient.files(status: "processing")
    end

    assert_received {:s3, :POST, create}
    assert create =~ "?uploads"
    assert_received {:s3, :PUT, first}
    assert first =~ "partNumber=1"
    assert_received {:s3, :PUT, second}
    assert second =~ "partNumber=2"
    assert_received {:s3, :POST, complete}
    assert complete =~ "uploadId=parts"
    assert_received {:s3, :GET, key}
    assert complete == key <> "?uploadId=parts"
    if probes == 2, do: assert_received({:s3, :GET, ^key})
    refute_received {:s3, _, _}
    assert UploadDisk.stats().devices == %{}
  end

  for initial <- [:unavailable, :lost],
      {name, replies, expected} <- [
        {:accepted, [:accepted], :ok},
        {:raced, [:precondition, :same], :ok},
        {:lost, [:lost, :same], :ok},
        {:conflicting, [:precondition, :different], :unknown},
        {:still_missing, [:lost, :missing], :unknown}
      ] do
    test "a new manifest retries conditional creation after #{initial} and two NoSuchKey reads (#{name})" do
      listen({:manifest, [unquote(initial), :missing, :missing] ++ unquote(replies), nil})
      result = Catalog.save(intent(), client: S3Client, create_only: true)

      assert_received {:manifest, :PUT, key, "*", data}
      assert %{"status" => "processing", "id" => id} = JSON.decode!(data)
      assert key == "/write-confirmation/.gsmlg-storage/objects/#{id}.json"
      assert_received {:manifest, :GET, ^key, nil, ""}
      assert_received {:manifest, :GET, ^key, nil, ""}
      assert_received {:manifest, :PUT, ^key, "*", ^data}
      for _ <- unquote(tl(replies)), do: assert_received({:manifest, :GET, ^key, nil, ""})
      refute_received {:manifest, _, _, _, _}
      assert_creation(result, unquote(expected), id)
    end
  end

  test "a late first creation confirmed by GET needs no second PUT" do
    for initial <- [:unavailable, :lost] do
      listen({:manifest, [initial, :missing, :same], nil})

      assert {:ok, %{status: "processing"}} =
               Catalog.save(intent(), client: S3Client, create_only: true)

      assert_received {:manifest, :PUT, key, "*", _}
      assert_received {:manifest, :GET, ^key, nil, ""}
      assert_received {:manifest, :GET, ^key, nil, ""}
      refute_received {:manifest, _, _, _, _}
    end
  end

  test "a missing bucket cannot authorize another conditional creation" do
    for initial <- [:unavailable, :lost],
        {first, last} <- [
          {:no_bucket, :no_bucket},
          {:no_bucket, :missing},
          {:missing, :no_bucket}
        ] do
      listen({:manifest, [initial, first, last], nil})

      assert {:error, %Error{code: :outcome_indeterminate, retryable: false}} =
               Catalog.save(intent(), client: S3Client, create_only: true)

      assert_received {:manifest, :PUT, key, "*", _}
      assert_received {:manifest, :GET, ^key, nil, ""}
      assert_received {:manifest, :GET, ^key, nil, ""}
      refute_received {:manifest, _, _, _, _}
    end
  end

  test "a lost update of an existing processing manifest cannot recreate a missing key" do
    for initial <- [:unavailable, :lost] do
      listen({:manifest, [initial, :missing, :missing], nil})
      file = %{intent() | id: Ecto.UUID.generate()}

      assert {:error, %Error{code: :outcome_indeterminate, retryable: false}} =
               Catalog.save(file, client: S3Client, create_only: true)

      assert_received {:manifest, :PUT, key, nil, _}
      assert_received {:manifest, :GET, ^key, nil, ""}
      assert_received {:manifest, :GET, ^key, nil, ""}
      refute_received {:manifest, _, _, _, _}
    end
  end

  defp assert_creation(result, :ok, id),
    do: assert({:ok, %{id: ^id, status: "processing"}} = result)

  defp assert_creation(result, :unknown, _),
    do: assert({:error, %Error{code: :outcome_indeterminate, retryable: false}} = result)

  defp intent do
    %StorageFile{
      tenant: "tenant",
      type: "attachment",
      filename: "note.txt",
      s3_key: "tenant/note.txt",
      content_type: "text/plain",
      status: "processing",
      size: 6
    }
  end

  test "a catalog fetch discards a truncated body and reads the replacement from the start" do
    assert {:ok, %{filename: "else.txt", s3_key: "tenant/else.txt", status: "active"}} =
             fetch_after_truncation(:different)
  end

  test "a catalog fetch returns the transport error after two truncated bodies" do
    assert {:error, %Error{category: :transport}} = fetch_after_truncation(:truncated)
  end

  defp fetch_after_truncation(second) do
    file = TestCatalogClient.insert_file!(%{intent() | status: "active"})
    key = ".gsmlg-storage/objects/#{file.id}.json"
    {:ok, backend} = S3Client.capture_backend()
    {:ok, data} = TestCatalogClient.get_object(backend, key)
    listen({:manifest, [:truncated, second], data})

    result = Catalog.fetch(file.id, client: S3Client)
    target = "/write-confirmation/" <> key
    assert_received {:manifest, :GET, ^target, nil, ""}
    assert_received {:manifest, :GET, ^target, nil, ""}
    refute_received {:manifest, _, _, _, _}
    result
  end

  test "a transient manifest read failure retries only the GET" do
    reads = :atomics.new(1, [])

    listen(fn ->
      if :atomics.add_get(reads, 1, 1) == 1 do
        :lost
      else
        {:ok, backend} = S3Client.capture_backend()
        {:ok, [%{key: key}]} = TestCatalogClient.list_objects(backend)
        {:ok, data} = TestCatalogClient.get_object(backend, key)
        [data]
      end
    end)

    saved =
      TestCatalogClient.insert_file!(%StorageFile{
        tenant: "browser",
        type: "browser_artifact",
        filename: "note.txt",
        s3_key: "browser/note.txt",
        content_type: "text/plain",
        status: "processing",
        size: 6
      })

    assert {:ok, ^saved} = Catalog.save(saved, client: S3Client)
    assert_received {:s3, :PUT, key}
    assert_received {:s3, :GET, ^key}
    assert_received {:s3, :GET, ^key}
    refute_received {:s3, _, _}
  end

  test "an earlier processing manifest with a different claim cannot confirm a lost claim PUT" do
    listen(fn ->
      {:ok, backend} = S3Client.capture_backend()
      {:ok, [%{key: key}]} = TestCatalogClient.list_objects(backend)
      {:ok, data} = TestCatalogClient.get_object(backend, key)
      [data]
    end)

    saved =
      TestCatalogClient.insert_file!(%StorageFile{
        tenant: "browser",
        type: "browser_artifact",
        filename: "note.txt",
        s3_key: "browser/note.txt",
        content_type: "text/plain",
        status: "processing",
        size: 6,
        metadata: %{"upload_claim" => "old"}
      })

    assert {:ok, ^saved} = Catalog.save(saved, client: S3Client)
    next = %{saved | metadata: %{"upload_claim" => "new"}}
    assert {:error, %Error{code: :outcome_indeterminate}} = Catalog.save(next, client: S3Client)

    for _ <- 1..2 do
      assert_received {:s3, :PUT, key}
      assert_received {:s3, :GET, ^key}
    end

    refute_received {:s3, _, _}
  end

  test "a confirmed payload cannot activate a replaced Browser claim" do
    attrs = %{
      filename: "note.txt",
      content_type: "text/plain",
      size: 6,
      checksum: Base.encode16(:crypto.hash(:sha256, "abcdef"), case: :lower),
      expires_at: DateTime.add(DateTime.utc_now(), 60, :second)
    }

    listen(fn ->
      [file] = TestCatalogClient.files(status: "processing")

      TestCatalogClient.mutate_manifest!(file.id, fn data ->
        put_in(data, ["metadata", "upload_claim"], Ecto.UUID.generate())
      end)

      ["abcdef"]
    end)

    {:ok, file} = Storage.prepare_upload("browser", "browser_artifact", attrs)
    assert :ok = Storage.write_upload(file.id, "abcdef")
    assert {:error, :invalid_upload_reservation} = Storage.finalize_upload(file.id)
    assert {:ok, %{status: "processing"}} = Catalog.fetch(file.id)
    assert {:ok, %{status: "deleted"}} = Storage.reject_upload(file)
    assert_received {:s3, :PUT, key}
    assert_received {:s3, :GET, ^key}
    refute_received {:s3, _, _}
  end

  defp upload(data), do: Storage.upload({"file.txt", data}, "tenant", "attachment")

  defp chunks(last),
    do: Stream.concat(Stream.map(1..80, fn _ -> :binary.copy("x", @chunk) end), [last])

  # Consume the signed body before dropping the response to a PUT or
  # CompleteMultipartUpload. Each request gets a fresh loopback socket.
  defp listen(readback) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :http_bin, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    Application.put_env(:gsmlg_storage, :s3_endpoint, "http://127.0.0.1:#{port}")
    owner = self()
    spawn_link(fn -> accept(listener, owner, readback) end)
    on_exit(fn -> :gen_tcp.close(listener) end)
  end

  defp accept(listener, owner, readback) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        {:ok, {:http_request, method, {:abs_path, target}, _}} = :gen_tcp.recv(socket, 0, 5_000)
        headers = headers(socket, %{})
        :ok = :inet.setopts(socket, packet: :raw)
        next = exchange(socket, owner, method, target, headers, readback)
        :gen_tcp.close(socket)
        accept(listener, owner, next)

      {:error, :closed} ->
        :ok
    end
  end

  # Keep only the small generated JSON manifest for exact comparison. File
  # payloads use the bounded, discarding consumer below.
  defp exchange(socket, owner, method, target, headers, {:manifest, replies, original}) do
    if method == :GET do
      refute Map.has_key?(headers, "range")
      refute Map.has_key?(headers, "if-match")
    end

    size = String.to_integer(headers["content-length"] || "0")
    assert size in 0..4096
    {:ok, data} = if size == 0, do: {:ok, ""}, else: :gen_tcp.recv(socket, size, 5_000)
    send(owner, {:manifest, method, target, headers["if-none-match"], data})
    [action | rest] = replies
    manifest_reply(socket, action, original)
    {:manifest, rest, original || data}
  end

  defp exchange(socket, owner, method, target, headers, readback) do
    consume(socket, String.to_integer(headers["content-length"] || "0"))
    send(owner, {:s3, method, target})
    reply(socket, method, target, readback)
    readback
  end

  defp manifest_reply(_, :lost, _), do: :ok
  defp manifest_reply(socket, :accepted, _), do: respond(socket, 0)

  defp manifest_reply(socket, :truncated, original) do
    :ok = respond(socket, byte_size(original))
    :ok = :gen_tcp.send(socket, binary_part(original, 0, byte_size(original) - 1))
  end

  defp manifest_reply(socket, action, original) when action in [:same, :different] do
    body =
      if action == :same, do: original, else: String.replace(original, "note.txt", "else.txt")

    respond(socket, byte_size(body))
    :gen_tcp.send(socket, body)
  end

  defp manifest_reply(socket, action, _) do
    {status, code} =
      case action do
        :unavailable -> {"503 Service Unavailable", "ServiceUnavailable"}
        :missing -> {"404 Not Found", "NoSuchKey"}
        :no_bucket -> {"404 Not Found", "NoSuchBucket"}
        :precondition -> {"412 Precondition Failed", "PreconditionFailed"}
      end

    body = "<Error><Code>#{code}</Code></Error>"

    :gen_tcp.send(socket, [
      "HTTP/1.1 #{status}\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n",
      body
    ])
  end

  defp headers(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, :http_eoh} ->
        acc

      {:ok, {:http_header, _, key, _, value}} ->
        headers(socket, Map.put(acc, String.downcase(to_string(key)), value))
    end
  end

  defp consume(_, 0), do: :ok

  defp consume(socket, left) do
    {:ok, bytes} = :gen_tcp.recv(socket, min(left, @chunk), 5_000)
    consume(socket, left - byte_size(bytes))
  end

  defp reply(socket, :POST, target, {scenario, readback}) do
    if target =~ "?uploads" do
      reply(socket, :POST, target, readback)
    else
      case scenario do
        :cleanup_error ->
          :gen_tcp.send(
            socket,
            "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
          )

        :oversized ->
          # HTTPFetch checks the declared size before consuming the body.
          respond(socket, 8_388_609)

        body when is_binary(body) ->
          :gen_tcp.send(socket, [
            "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n",
            body
          ])
      end
    end
  end

  defp reply(socket, :PUT, _, {:malformed_put, _}) do
    respond(socket, 1)
    :gen_tcp.send(socket, "<")
  end

  defp reply(socket, method, target, {_, readback}),
    do: reply(socket, method, target, readback)

  defp reply(socket, :GET, _, readback) do
    case readback.() do
      :lost ->
        :ok

      :not_found ->
        :gen_tcp.send(
          socket,
          "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        )

      chunks ->
        size = if is_list(chunks), do: IO.iodata_length(chunks), else: @size
        respond(socket, size)
        Enum.each(chunks, fn bytes -> :ok = :gen_tcp.send(socket, bytes) end)
    end
  end

  defp reply(socket, :POST, target, _) do
    if target =~ "?uploads" do
      body =
        "<InitiateMultipartUploadResult><UploadId>parts</UploadId></InitiateMultipartUploadResult>"

      respond(socket, byte_size(body))
      :gen_tcp.send(socket, body)
    end
  end

  defp reply(socket, :PUT, target, _) do
    if target =~ "partNumber=", do: respond(socket, 0)
  end

  defp reply(socket, _, _, _), do: respond(socket, 0)

  defp respond(socket, size) do
    :gen_tcp.send(
      socket,
      "HTTP/1.1 200 OK\r\nETag: \"constant\"\r\nContent-Length: #{size}\r\nConnection: close\r\n\r\n"
    )
  end
end
