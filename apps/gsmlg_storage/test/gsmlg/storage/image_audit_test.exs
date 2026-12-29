defmodule GSMLG.Storage.ImageAuditTest do
  use ExUnit.Case, async: true

  alias GSMLG.Storage.{ImageAudit, S3Client}

  @prefix ".gsmlg-storage/objects/"
  @token "sensitive/next+page="

  defmodule Transport do
    @behaviour ExStorageServiceSdk.Transport
    alias ExStorageServiceSdk.S3.Response

    @impl true
    def request(url, request, _) do
      uri = URI.parse(url)
      key = String.replace_prefix(URI.decode(uri.path), "/images/", "")

      id =
        case request.operation do
          "ListObjectsV2" ->
            query = URI.decode_query(uri.query)
            send(self(), {:list, query})
            {:list, query["continuation-token"]}

          "GetObject" ->
            send(self(), {:get, key})
            {:get, key}

          "HeadObject" ->
            {:head, key}
        end

      {status, mime, body} = Process.get(id, {404, "application/xml", ""})
      headers = [{"content-length", to_string(byte_size(body))}, {"content-type", mime}]
      bytes = if request.operation == "HeadObject", do: "", else: body
      {:ok, %Response{status: status, headers: headers, body: bytes, controller: self()}}
    end

    @impl true
    def consume(%{body: bytes}, acc, reducer, _) do
      mid = div(byte_size(bytes), 2)
      <<left::binary-size(mid), right::binary>> = bytes

      with {:ok, acc} <- reducer.(left, acc),
           {:ok, acc} <- reducer.(right, acc),
           do: {:ok, acc, %{}}
    end

    @impl true
    def close(_response), do: :ok
  end

  setup do
    {:ok, backend} =
      S3Client.capture_backend(
        s3_bucket: "images",
        s3_endpoint: "https://images.invalid",
        s3_access_key_id: "readonly-example",
        s3_secret_access_key: "example-secret"
      )

    %{backend: put_in(backend.client.transport, Transport)}
  end

  defp scan(backend, opts \\ []) do
    ImageAudit.scan(backend, &send(self(), &1), Keyword.put(opts, :pause_ms, 0))
  end

  test "screens clean images, separates shared intact bytes and confirms changed bytes", %{
    backend: backend
  } do
    clean = manifest("private.png", "clean")
    old = manifest("private.", "source TIFF", mime: "image/tiff", shared: true)
    intact = manifest("intact.png", "good", shared: true)
    edited = manifest("changed.png", "same", shared: true)
    page([clean, old, intact, edited])
    original("private.", "jpeg", "image/jpeg")
    original("changed.png", "size")

    assert {:ok, %{screened: 1, risk: 1, damaged: 2, unknown: 0}} = scan(backend)
    refute_received {:get, "private.png"}
    assert_received %{result: :damaged, evidence: clues, ref: ref}
    assert ref == digest(old)

    assert Enum.sort(clues) ==
             Enum.sort([
               :checksum_mismatch,
               :legacy_key,
               :shared_key,
               :size_mismatch,
               :mime_mismatch
             ])

    assert_received %{result: :risk, evidence: [:checksum_match, :shared_key]}
    assert_received %{result: :damaged, evidence: [:checksum_mismatch, :shared_key]}
    assert_received %{event: :page, resume: nil}
  end

  test "verify-all finds equal-length corruption without a metadata clue", %{backend: backend} do
    page([manifest("hidden.png", "abcd"), manifest("normal.png", "good")])
    original("hidden.png", "dcba")

    assert {:ok, %{verified: 1, damaged: 1}} = scan(backend, verify_all: true)
    assert_received %{result: :damaged, evidence: [:checksum_mismatch]}
  end

  test "never counts read failures or missing checksums as proven damage", %{backend: backend} do
    page([
      manifest("missing.png", "a"),
      manifest("denied.png", "b"),
      manifest("unreadable.png", "c", shared: true),
      manifest("no-hash.png", "d", checksum: nil),
      manifest("pending.png", "e", status: "processing"),
      manifest("not-an-image", "f", mime: "text/plain")
    ])

    Process.delete({:head, "missing.png"})
    Process.put({:head, "denied.png"}, {403, "application/xml", ""})
    Process.put({:get, "unreadable.png"}, {403, "application/xml", ""})
    assert {:ok, %{missing: 1, unknown: 3, skipped: 2, damaged: 0}} = scan(backend)
    assert_received %{result: :missing, evidence: [:not_found]}
    assert_received %{result: :unknown, evidence: [:head_failed]}
    assert_received %{result: :unknown, evidence: [:read_failed, :shared_key]}
    assert_received %{result: :unknown, evidence: [:no_checksum]}
    refute_received {:get, "no-hash.png"}
  end

  test "resumes at the next page, rejects another backend or policy and redacts identifiers", %{
    backend: backend
  } do
    first = manifest("sensitive.", "good", shared: true)
    second = manifest("secret.png", "normal")
    page([first], nil, @token)
    page([second], @token)

    assert {:ok, %{risk: 1, screened: 0}} = scan(backend, page_size: 1, max_pages: 1)
    assert_received {:list, %{"prefix" => @prefix, "max-keys" => "1"}}
    refute_received {:list, _}
    refute_received {:get, ^second}
    assert_received %{event: :finding} = finding
    assert_received %{event: :page, resume: cursor} = progress
    report = JSON.encode!([finding, progress])

    refute String.contains?(report, [
             first,
             "sensitive",
             "example-secret",
             "images.invalid",
             @token
           ])

    assert {:error, :invalid_resume} = scan(%{backend | id: "other"}, resume: cursor)
    assert {:error, :invalid_resume} = scan(backend, resume: cursor, verify_all: true)
    refute_received {:list, _}

    assert {:ok, %{screened: 1, risk: 0}} = scan(backend, resume: cursor)
    assert_received {:list, %{"continuation-token" => @token}}
    assert_received {:get, ^second}
    assert_received %{event: :page, resume: nil}
  end

  test "an incomplete listing cannot report success and malformed manifests do not abort a page",
       %{backend: backend} do
    page([@prefix <> "bad.json", manifest("ok.png", "ok")], nil, @token)

    assert {:error, :listing_failed} = scan(backend)
    assert_received %{event: :finding, result: :unknown, evidence: [:manifest_unavailable]}
    assert_received %{event: :page, counts: %{screened: 1}, resume: cursor}
    assert is_binary(cursor)
  end

  test "oversized manifests and interrupted original reads remain unknown", %{backend: backend} do
    large = manifest("large.png", "normal")
    short = manifest("short.png", "intact", shared: true)
    page([large, short])
    Process.put({:get, large}, {200, "application/json", :binary.copy(" ", 1_048_577)})
    Process.put({:get, "short.png"}, {200, "image/png", "truncated"})

    assert {:ok, %{unknown: 2, damaged: 0}} = scan(backend)
    assert_received %{result: :unknown, evidence: [:manifest_unavailable]}
    assert_received %{result: :unknown, evidence: [:read_failed, :shared_key]}
  end

  test "the task refuses an implicit default destination" do
    assert_raise Mix.Error, ~r/Check audit options/, fn ->
      Mix.Tasks.Storage.AuditImages.run([])
    end
  end

  test "refuses invalid limits before listing objects", %{backend: backend} do
    assert {:error, :invalid_options} = scan(backend, page_size: 0)
    assert {:error, :invalid_options} = scan(backend, max_pages: -1)
    assert {:error, :invalid_resume} = scan(backend, resume: "invalid")
    refute_received {:list, _}
  end

  defp page(keys, token \\ nil, next \\ nil) do
    entries = Enum.map_join(keys, &"<Contents><Key>#{&1}</Key></Contents>")
    cursor = if next, do: "<NextContinuationToken>#{next}</NextContinuationToken>", else: ""

    xml = """
    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
      <EncodingType>url</EncodingType><IsTruncated>#{not is_nil(next)}</IsTruncated>
      #{entries}#{cursor}
    </ListBucketResult>
    """

    Process.put({:list, token}, {200, "application/xml", xml})
  end

  defp manifest(key, body, opts \\ []) do
    id = Ecto.UUID.generate()
    path = @prefix <> id <> ".json"
    mime = Keyword.get(opts, :mime, "image/png")
    original(key, body, mime)

    bytes =
      JSON.encode!(%{
        version: 1,
        id: id,
        tenant: "test",
        type: "attachment",
        filename: "sensitive_name",
        s3_key: key,
        content_type: mime,
        size: byte_size(body),
        checksum: Keyword.get(opts, :checksum, digest(body)),
        variants: if(opts[:shared], do: %{thumb: %{s3_key: key}}, else: %{}),
        status: Keyword.get(opts, :status, "active"),
        inserted_at: "2026-11-13T00:00:00Z",
        updated_at: "2026-11-13T00:00:00Z"
      })

    Process.put({:get, path}, {200, "application/json", bytes})
    path
  end

  defp original(key, bytes, mime \\ "image/png") do
    Process.put({:get, key}, {200, mime, bytes})
    Process.put({:head, key}, {200, mime, bytes})
  end

  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
