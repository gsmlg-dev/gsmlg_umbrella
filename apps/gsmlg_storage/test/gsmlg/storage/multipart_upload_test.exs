defmodule GSMLG.Storage.MultipartUploadTest do
  use ExUnit.Case, async: false

  import SweetXml, only: [sigil_x: 2]

  alias GSMLG.Repo
  alias GSMLG.Storage
  alias GSMLG.Storage.{S3Client, StorageFile, TestCatalogClient}

  @moduletag :tmp_dir
  @part_size 5_242_880

  defmodule TimeoutOnce do
    @behaviour ExStorageServiceSdk.Transport
    alias ExStorageServiceSdk.Transport.HTTPFetch

    @impl true
    def request(url, %{operation: "UploadPart"} = request, opts) do
      second? = String.contains?(url, "partNumber=2")

      if second? do
        send(
          self(),
          {:budget, opts[:attempt], opts[:timeout], opts[:overall_timeout],
           opts[:write_idle_timeout]}
        )
      end

      if opts[:attempt] == 1 and second? do
        code =
          if opts[:write_idle_timeout] == 1_500 do
            [prefix] = Enum.take(opts[:body_source], 1)
            send(self(), {:partial, prefix})
            :write_idle_timeout
          else
            :request_timeout
          end

        {:error, ExStorageServiceSdk.Error.new(:transport, "timed out", code: code)}
      else
        HTTPFetch.request(url, request, opts)
      end
    end

    def request(url, %{operation: "CompleteMultipartUpload"} = request, opts) do
      send(self(), {:complete_budget, opts[:timeout], opts[:max_attempts]})
      HTTPFetch.request(url, request, opts)
    end

    def request(url, request, opts), do: HTTPFetch.request(url, request, opts)

    @impl true
    defdelegate consume(response, acc, reducer, opts), to: HTTPFetch

    @impl true
    defdelegate close(response), to: HTTPFetch
  end

  defmodule S3Server do
    import Plug.Conn

    def init(options), do: options

    def call(conn, options) do
      conn = fetch_query_params(conn)
      {:ok, body, conn} = read_all(conn, [])

      send(options[:test_pid], {
        :s3_request,
        conn.method,
        conn.query_params,
        body,
        get_req_header(conn, "authorization")
      })

      respond(conn, body, options)
    end

    defp respond(%{method: "POST", query_params: %{"uploads" => _}} = conn, _, options) do
      upload_id =
        case options[:initiate] do
          :missing -> ""
          :empty -> "<UploadId></UploadId>"
          _ -> "<UploadId>test-upload-id</UploadId>"
        end

      xml(conn, 200, """
      <InitiateMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
        <Bucket>multipart-test</Bucket><Key>attachment.pdf</Key>#{upload_id}
      </InitiateMultipartUploadResult>
      """)
    end

    defp respond(%{method: "PUT", query_params: %{"partNumber" => "2"}} = conn, body, options) do
      if :atomics.add_get(options[:part_calls], 1, 1) <= options[:unavailable] do
        xml(conn, 503, "<Error><Code>ServiceUnavailable</Code></Error>")
      else
        part_response(conn, body, options)
      end
    end

    defp respond(%{method: "PUT", query_params: %{"partNumber" => _}} = conn, body, options) do
      part_response(conn, body, options)
    end

    defp respond(%{method: "POST", query_params: %{"uploadId" => _}} = conn, body, options) do
      cond do
        GSMLG.Storage.MultipartUploadTest.complete_parts(body) != options[:complete] or
            options[:fail_complete] == true ->
          xml(conn, 400, "<Error><Code>MalformedXML</Code></Error>")

        options[:fail_complete] == :embedded ->
          xml(conn, 200, "<Error><Code>InternalError</Code></Error>")

        true ->
          result = """
          <CompleteMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
            <Location>http://localhost/multipart-test/attachment.pdf</Location>
            <Bucket>multipart-test</Bucket><Key>attachment.pdf</Key><ETag>"complete"</ETag>
          </CompleteMultipartUploadResult>
          """

          result =
            case options[:complete_response] do
              :trailing_root ->
                result <> "<Error><Code>InternalError</Code></Error>"

              :trailing_garbage ->
                result <> "garbage"

              :dtd ->
                ~s(<!DOCTYPE CompleteMultipartUploadResult [<!ENTITY etag "complete">]>) <>
                  String.replace(result, ~s(<ETag>"complete"</ETag>), "<ETag>&etag;</ETag>")

              _ ->
                result
            end

          xml(conn, 200, result)
      end
    end

    defp respond(%{method: "DELETE", query_params: %{"uploadId" => _}} = conn, _, _) do
      send_resp(conn, 204, "")
    end

    defp respond(%{method: "DELETE"} = conn, _, _), do: send_resp(conn, 204, "")

    defp part_response(conn, body, options) do
      case options[:etag] do
        :missing -> send_resp(conn, 200, "")
        :empty -> conn |> put_resp_header("etag", "") |> send_resp(200, "")
        {:value, value} -> conn |> put_resp_header("etag", value) |> send_resp(200, "")
        _ -> conn |> put_resp_header("etag", etag(body)) |> send_resp(200, "")
      end
    end

    defp read_all(conn, chunks) do
      case read_body(conn, length: 1_048_576) do
        {:more, chunk, conn} -> read_all(conn, [chunk | chunks])
        {:ok, chunk, conn} -> {:ok, IO.iodata_to_binary(Enum.reverse([chunk | chunks])), conn}
      end
    end

    defp xml(conn, status, body),
      do: conn |> put_resp_content_type("application/xml") |> send_resp(status, body)

    defp etag(body), do: "\"" <> Base.encode16(:crypto.hash(:md5, body), case: :lower) <> "\""
  end

  setup context do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    TestCatalogClient.setup!()
    {:ok, _} = Application.ensure_all_started(:gaoxy_http)
    {:ok, _} = Application.ensure_all_started(:http_fetch)

    content = "%PDF-1.7\n" <> :binary.copy("attachment-content\n", 300_000)
    <<first::binary-size(@part_size), second::binary>> = content
    path = Path.join(context.tmp_dir, "attachment.pdf")
    File.write!(path, content)

    part_etag = fn bytes ->
      case context[:etag] do
        {:value, value} -> value
        _ -> etag(bytes)
      end
    end

    complete = %{
      "CompleteMultipartUpload" => %{
        "Part" => [
          %{"PartNumber" => "1", "ETag" => part_etag.(first)},
          %{"PartNumber" => "2", "ETag" => part_etag.(second)}
        ]
      }
    }

    options =
      Keyword.merge(
        [
          test_pid: self(),
          complete: complete,
          part_calls: :atomics.new(1, []),
          unavailable: context[:unavailable] || 0
        ],
        context
        |> Map.take([:initiate, :etag, :fail_complete, :complete_response])
        |> Map.to_list()
      )

    server =
      start_supervised!(
        {Gaoxy.HTTP, plug: {S3Server, options}, port: 0, limits: %{max_bytes: 8_388_608}}
      )

    {:ok, {_, port}} = Gaoxy.info(server, :http).local
    keys = [:s3_bucket, :s3_endpoint, :upload_reservation_dir]
    previous = Map.new(keys, &{&1, Application.fetch_env(:gsmlg_storage, &1)})
    Application.put_env(:gsmlg_storage, :s3_bucket, "multipart-test")
    Application.put_env(:gsmlg_storage, :s3_endpoint, "http://127.0.0.1:#{port}")
    Application.put_env(:gsmlg_storage, :upload_reservation_dir, context.tmp_dir)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:gsmlg_storage, key, value)
        {key, :error} -> Application.delete_env(:gsmlg_storage, key)
      end)
    end)

    {:ok, backend} = S3Client.capture_backend()

    %{
      content: content,
      first: first,
      second: second,
      path: path,
      backend: backend,
      complete: complete
    }
  end

  test "the admin Plug upload sends bounded parts and publishes only when complete", ctx do
    input = %Plug.Upload{path: ctx.path, filename: "upload.pdf", content_type: "text/plain"}
    assert {:ok, file} = Storage.upload(input, "admin", "attachment")
    assert file.status == "active"
    assert file.content_type == "application/pdf"
    assert file.size == byte_size(ctx.content)
    assert file.checksum == sha256(ctx.content)
    assert_received {:s3_request, "PUT", %{"partNumber" => "1"}, first, _}
    assert_received {:s3_request, "PUT", %{"partNumber" => "2"}, second, _}
    assert first == ctx.first
    assert second == ctx.second
    assert_received {:s3_request, "POST", %{"uploadId" => _}, _, _}
  end

  @tag unavailable: 1
  test "a transient 503 replays just the failed part from the stage", ctx do
    event = [:gsmlg, :storage, :upload_part, :attempt]
    :ok = :telemetry.attach(__MODULE__, event, &__MODULE__.record_attempt/4, self())
    on_exit(fn -> :telemetry.detach(__MODULE__) end)
    stream = File.stream!(ctx.path, 65_536) |> Stream.each(fn _ -> send(self(), :chunk) end)
    source = {:stream, "check.pdf", byte_size(ctx.content), stream}
    assert {:ok, %{status: "active"}} = Storage.upload(source, "admin", "attachment")
    for _ <- 1..ceil(byte_size(ctx.content) / 65_536), do: assert_received(:chunk)
    refute_received :chunk
    assert_received {:attempt, %{number: 2, attempt: 1, result: 503}}
    assert_received {:attempt, %{number: 2, attempt: 2, result: 200}}
    assert_received {:s3_request, "PUT", %{"partNumber" => "1"}, _, _}

    for _ <- 1..2 do
      assert_received {:s3_request, "PUT", %{"partNumber" => "2", "uploadId" => "test-upload-id"},
                       bytes, [_]}

      assert bytes == ctx.second
    end

    refute_received {:s3_request, "PUT", _, _, _}
    assert_received {:s3_request, "POST", %{"uploadId" => "test-upload-id"}, _, _}
    refute_received {:s3_request, "DELETE", _, _, _}
  end

  def record_attempt(_, _, metadata, pid), do: send(pid, {:attempt, metadata})

  test "only a replayable numbered part retries a closed socket reported as einval" do
    alias ExStorageServiceSdk.{Error, S3.Retry}
    alias S3Client.PartTransport

    error = {:error, Error.new(:transport, "socket closed", code: :einval)}
    opts = [replayable: true, max_attempts: 3, base_delay: 0]

    assert {:error, %Error{code: :einval, attempt: 3}} =
             Retry.run("UploadPart", opts, fn attempt, _ ->
               send(self(), {:retry, attempt})
               PartTransport.retry_result(error, "UploadPart", [attempt: attempt] ++ opts)
             end)

    for i <- 1..3, do: assert_received({:retry, ^i})
    refute_received {:retry, _}
    first = [attempt: 1] ++ opts

    assert ^error =
             PartTransport.retry_result(
               error,
               "UploadPart",
               Keyword.put(first, :replayable, false)
             )

    for operation <- ~w(PutObject CreateMultipartUpload CompleteMultipartUpload) do
      assert ^error = PartTransport.retry_result(error, operation, first)
    end
  end

  test "a shorter caller write idle limit survives a part retry", ctx do
    client = %{ctx.backend.client | transport: TimeoutOnce, write_idle_timeout: 1_500}
    backend = %{ctx.backend | client: client}
    assert :ok = S3Client.put_file(backend, "attachment.pdf", ctx.path, "application/pdf")
    assert_received {:budget, 1, 60_000, 183_000, 1_500}
    assert_received {:budget, 2, 60_000, 183_000, 1_500}
    assert_received {:partial, prefix}
    assert prefix == binary_part(ctx.second, 0, 65_536)
    assert_received {:s3_request, "PUT", %{"partNumber" => "2"}, replay, _}
    assert replay == ctx.second
    assert_received {:complete_budget, 60_000, 1}
    refute_received {:complete_budget, _, _}
  end

  test "only the default completion budget scales for assembly of large objects" do
    gib = 1_073_741_824
    assert S3Client.completion_timeout(60_000, div(gib, 2)) == 60_000
    assert S3Client.completion_timeout(60_000, gib) == 60_000
    assert S3Client.completion_timeout(60_000, 2 * gib) == 120_000
    assert S3Client.completion_timeout(60_000, 5 * gib) == 300_000
    assert S3Client.completion_timeout(60_000, 6 * gib) == 300_000
    assert S3Client.completion_timeout(15_000, 5 * gib) == 15_000
    assert S3Client.completion_timeout(:infinity, 5 * gib) == :infinity
  end

  test "a request timeout leaves a separate bounded budget for the same part", ctx do
    backend = put_in(ctx.backend, [:client, Access.key!(:transport)], TimeoutOnce)

    assert :ok =
             S3Client.put_file(backend, "attachment.pdf", ctx.path, "application/pdf")

    assert_received {:budget, 1, 60_000, 183_000, 5_000}
    assert_received {:budget, 2, 60_000, 183_000, 5_000}
    assert_received {:s3_request, "PUT", %{"partNumber" => "1"}, _, _}
    assert_received {:s3_request, "PUT", %{"partNumber" => "2"}, second, _}
    assert second == ctx.second
    assert_received {:s3_request, "POST", %{"uploadId" => "test-upload-id"}, _, _}
    refute_received {:s3_request, "DELETE", _, _, _}
  end

  @tag unavailable: 10
  test "persistent 503 stops at three attempts, aborts and leaves no active manifest", ctx do
    assert {:error, %ExStorageServiceSdk.Error{http_status: 503, attempt: 3}} =
             Storage.upload(ctx.path, "admin", "attachment")

    for _ <- 1..3, do: assert_received({:s3_request, "PUT", %{"partNumber" => "2"}, _, _})
    refute_received {:s3_request, "PUT", %{"partNumber" => "2"}, _, _}
    assert_received {:s3_request, "DELETE", %{"uploadId" => "test-upload-id"}, _, _}
    refute_received {:s3_request, "POST", %{"uploadId" => _}, _, _}
    assert TestCatalogClient.count(status: "active") == 0
  end

  @tag etag: :missing
  test "a failed file part aborts the multipart upload and never activates its manifest", ctx do
    assert {:error, _} = Storage.upload(ctx.path, "admin", "attachment")
    assert_received {:s3_request, "DELETE", %{"uploadId" => _}, _, _}
    refute_received {:s3_request, "POST", %{"uploadId" => _}, _, _}
    assert TestCatalogClient.count(status: "active") == 0
    assert TestCatalogClient.count(status: "deleted") == 1
  end

  test "finalizes an attachment larger than 5 MiB using standard multipart S3 responses",
       context do
    checksum = sha256(context.content)

    attrs = %{
      filename: "attachment.pdf",
      content_type: "application/pdf",
      size: byte_size(context.content),
      checksum: checksum,
      expires_at: DateTime.add(DateTime.utc_now(), 300, :second)
    }

    assert {:ok, %StorageFile{status: "processing"} = reservation} =
             Storage.prepare_upload("documents", "attachment", attrs)

    assert :ok = Storage.write_upload(reservation.id, context.first)
    assert :ok = Storage.write_upload(reservation.id, context.second)

    assert {:ok, %StorageFile{status: "active", checksum: ^checksum} = active} =
             Storage.finalize_upload(reservation.id, s3_client: S3Client)

    assert %StorageFile{status: "active"} = Storage.get(active.id)
    assert Repo.get(StorageFile, active.id) == nil
    refute File.exists?(Path.join(context.tmp_dir, reservation.id))

    assert_receive {:s3_request, "POST", %{"uploads" => _}, _, ["AWS4-HMAC-SHA256 " <> _]}

    assert_receive {:s3_request, "PUT", %{"partNumber" => "1", "uploadId" => "test-upload-id"},
                    first, ["AWS4-HMAC-SHA256 " <> _]}

    assert_receive {:s3_request, "PUT", %{"partNumber" => "2", "uploadId" => "test-upload-id"},
                    second, ["AWS4-HMAC-SHA256 " <> _]}

    assert byte_size(first) == @part_size
    assert byte_size(first <> second) == attrs.size
    assert first <> second == context.content
    assert sha256(first <> second) == checksum

    assert_receive {:s3_request, "POST", %{"uploadId" => "test-upload-id"}, complete_body,
                    ["AWS4-HMAC-SHA256 " <> _]}

    assert complete_parts(complete_body) == context.complete
    refute_received {:s3_request, "DELETE", _, _, _}
  end

  @tag etag: {:value, ~s("a&b")}
  test "multipart completion XML round-trips ETag entities without changing ordered parts",
       context do
    assert :ok =
             S3Client.put_file(context.backend, "attachment.pdf", context.path, "application/pdf")

    assert_receive {:s3_request, "POST", %{"uploadId" => "test-upload-id"}, complete_body, _}
    assert complete_body =~ "a&amp;b"
    assert complete_parts(complete_body) == context.complete

    assert context.complete["CompleteMultipartUpload"]["Part"] == [
             %{"PartNumber" => "1", "ETag" => ~s("a&b")},
             %{"PartNumber" => "2", "ETag" => ~s("a&b")}
           ]

    refute_received {:s3_request, "DELETE", _, _, _}
  end

  for invalid <- [:missing, :empty] do
    @tag initiate: invalid
    test "returns an error for a #{invalid} initiation UploadId", context do
      assert {:error, _} =
               S3Client.put_file(
                 context.backend,
                 "attachment.pdf",
                 context.path,
                 "application/pdf"
               )

      assert_receive {:s3_request, "POST", %{"uploads" => _}, _, _}
      refute_received {:s3_request, "PUT", _, _, _}
      refute_received {:s3_request, "DELETE", _, _, _}
    end

    @tag etag: invalid
    test "aborts an initiated upload with a #{invalid} part ETag", context do
      assert {:error, _} =
               S3Client.put_file(
                 context.backend,
                 "attachment.pdf",
                 context.path,
                 "application/pdf"
               )

      assert_receive {:s3_request, "PUT", %{"partNumber" => "1"}, _, _}
      assert_receive {:s3_request, "DELETE", %{"uploadId" => "test-upload-id"}, _, _}
      refute_received {:s3_request, "PUT", %{"partNumber" => "2"}, _, _}
      refute_received {:s3_request, "POST", %{"uploadId" => _}, _, _}
    end
  end

  @tag fail_complete: true
  test "aborts an upload when completing its parts fails", context do
    assert {:error, _} =
             S3Client.put_file(context.backend, "attachment.pdf", context.path, "application/pdf")

    assert_receive {:s3_request, "POST", %{"uploadId" => "test-upload-id"}, _, _}
    assert_receive {:s3_request, "DELETE", %{"uploadId" => "test-upload-id"}, _, _}
  end

  @tag fail_complete: :embedded
  test "aborts an upload when completion returns an error inside HTTP 200", context do
    assert {:error, _} =
             S3Client.put_file(context.backend, "attachment.pdf", context.path, "application/pdf")

    assert_receive {:s3_request, "POST", %{"uploadId" => "test-upload-id"}, _, _}
    assert_receive {:s3_request, "DELETE", %{"uploadId" => "test-upload-id"}, _, _}
  end

  for malformed <- [:trailing_root, :trailing_garbage, :dtd] do
    @tag complete_response: malformed
    test "aborts an upload when completion XML contains #{malformed}", context do
      assert {:error, %ExStorageServiceSdk.Error{category: :protocol}} =
               S3Client.put_file(
                 context.backend,
                 "attachment.pdf",
                 context.path,
                 "application/pdf"
               )

      assert_receive {:s3_request, "POST", %{"uploadId" => "test-upload-id"}, _, _}
      assert_receive {:s3_request, "DELETE", %{"uploadId" => "test-upload-id"}, _, _}
    end
  end

  def complete_parts(xml) do
    parts =
      SweetXml.xpath(
        xml,
        ~x"/*[local-name()='CompleteMultipartUpload']/*[local-name()='Part']"l,
        part_number: ~x"./*[local-name()='PartNumber']/text()"s,
        etag: ~x"./*[local-name()='ETag']/text()"s
      )

    %{
      "CompleteMultipartUpload" => %{
        "Part" => Enum.map(parts, &%{"PartNumber" => &1.part_number, "ETag" => &1.etag})
      }
    }
  end

  defp etag(body), do: "\"" <> Base.encode16(:crypto.hash(:md5, body), case: :lower) <> "\""
  defp sha256(body), do: :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)
end
