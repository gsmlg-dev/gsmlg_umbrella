defmodule GSMLG.Storage.S3Client do
  @moduledoc """
  S3 client for storage operations.

  Captures an independent S3 connection with `ExStorageServiceSdk`, supporting
  ESS, MinIO and other S3-compatible endpoints. Service and transport failures are
  returned as `{:error, %ExStorageServiceSdk.Error{}}`; `http_status` carries the
  S3 status (404, 412, 416, ...).
  """

  require Logger

  alias ExStorageServiceSdk.Error

  alias GSMLG.Storage.UploadSource

  # The SDK handles retries internally. Observe each actual HTTP attempt,
  # including a timeout hidden by a later success, without logging signed URLs.
  defmodule PartTransport do
    @moduledoc false
    @behaviour ExStorageServiceSdk.Transport
    alias ExStorageServiceSdk.Transport.HTTPFetch

    @impl true
    def request(url, request, opts) do
      {number, opts} = Keyword.pop!(opts, :storage_part_number)
      {elapsed, result} = :timer.tc(fn -> HTTPFetch.request(url, request, opts) end)

      :telemetry.execute(
        [:gsmlg, :storage, :upload_part, :attempt],
        %{duration_ms: div(elapsed, 1_000)},
        %{number: number, attempt: opts[:attempt], result: outcome(result)}
      )

      retry_result(result, request.operation, opts)
    end

    # Activating a closed HTTP socket can return :einval. Only a pinned,
    # repeatable UploadPart may use the SDK's existing retry allowance.
    # Record the original reason above and preserve it on exhaustion.
    @doc false
    def retry_result(
          {:error, %Error{category: :transport, code: :einval} = error} = result,
          "UploadPart",
          opts
        ) do
      case {opts[:replayable], opts[:attempt], opts[:max_attempts]} do
        {true, attempt, maximum}
        when is_integer(attempt) and is_integer(maximum) and attempt < maximum ->
          {:error, %{error | code: :transport_failure}}

        _ ->
          result
      end
    end

    def retry_result(result, _, _), do: result

    defp outcome({:ok, %{status: status}}), do: status
    defp outcome({:error, %Error{code: code}}) when is_atom(code) and not is_nil(code), do: code
    defp outcome(_), do: :transport_error

    @impl true
    defdelegate consume(response, acc, reducer, opts), to: HTTPFetch

    @impl true
    defdelegate close(response), to: HTTPFetch
  end

  @doc "Builds a storage SDK client with bounded HTTP/1 socket writes."
  def new(opts) do
    # A write idle deadline makes HTTPFetch split large sends into 16 KiB
    # writes. Keep the SDK's overall deadline and signed upload stream.
    ExStorageServiceSdk.new(Keyword.put_new(opts, :write_idle_timeout, 60_000))
  end

  @doc "Captures one immutable S3 connection for an entire inventory operation."
  def capture_backend(config \\ Application.get_all_env(:gsmlg_storage)) do
    config = backend_config(config)

    with {:ok, access, secret} <- backend_credentials(config),
         {:ok, endpoint} <- endpoint(config),
         {:ok, client} <-
           new(
             endpoint: endpoint,
             region: config.region,
             access_key_id: access,
             secret_access_key: secret
           ) do
      {:ok, %{bucket: config.bucket, client: client, id: fingerprint(config)}}
    end
  end

  @doc "A backend identity that remains available even when configuration is invalid."
  def current_backend_id(config \\ Application.get_all_env(:gsmlg_storage)),
    do: config |> backend_config() |> fingerprint()

  @doc "One ordered page. The caller may stop at any key, even if it deletes that key."
  def list_keys(%{client: client, bucket: bucket}, prefix, after_key, limit) do
    input = %{"Prefix" => prefix, "MaxKeys" => limit}
    input = if after_key, do: Map.put(input, "StartAfter", after_key), else: input

    with {:ok, page} <-
           ExStorageServiceSdk.list_objects_v2(client, bucket, input,
             max_control_bytes: 1_048_576
           ),
         more when is_boolean(more) <- page["IsTruncated"],
         objects when is_list(objects) <- page["Contents"] || [] do
      {:ok, Enum.map(objects, & &1["Key"]), more}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_cleanup_page}
    end
  end

  @doc false
  def get_manifest(%{client: client, bucket: bucket}, key, opts \\ []) do
    opts = Keyword.merge(opts, max_body_bytes: 1_048_576, max_control_bytes: 1_048_576)

    case ExStorageServiceSdk.get_object(client, bucket, key, %{}, opts) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, _} -> {:error, :invalid_storage_manifest}
      {:error, _} = error -> error
    end
  end

  @doc false
  def confirm_manifest(backend, key) do
    {_, result} = manifest_reads(backend, key)
    result
  end

  defp manifest_reads(backend, key) do
    # The caller may hold an advisory lock. Both reads share five seconds.
    confirmation_reads(:manifest, 5_000, fn timeout ->
      get_manifest(backend, key, timeout: timeout, max_attempts: 1, skip_region_correction: true)
    end)
  end

  # The very first write also needs the condition. A late first request
  # must not overwrite a later activation of this processing intent.
  @doc false
  def create_manifest(backend, key, data) do
    result = create_once(backend, key, data, backend.client.timeout)

    confirm_write(result, :manifest, fn -> verify_creation(result, backend, key, data) end)
  end

  defguardp missing_key(error)
            when error.category == :service and error.http_status == 404 and
                   error.code == "NoSuchKey"

  defp verify_creation(result, backend, key, data) do
    deadline = System.monotonic_time(:millisecond) + 5_000

    case manifest_reads(backend, key) do
      {_, {:ok, ^data}} ->
        true

      {{:error, first}, {:error, last}} when missing_key(first) and missing_key(last) ->
        recover_create(result, backend, key, data, deadline)

      _ ->
        false
    end
  catch
    _, _ -> false
  end

  defp create_once(%{client: client, bucket: bucket}, key, data, timeout) do
    input = %{"ContentType" => "application/json", "IfNoneMatch" => "*"}

    case ExStorageServiceSdk.put_object(client, bucket, key, data, input,
           timeout: timeout,
           max_attempts: 1,
           skip_region_correction: true
         ) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  # A lost response can race the original PUT just like a 503. Only a
  # fresh, conditional intent and two NoSuchKey responses reach this path.
  defp recover_create({:error, %Error{} = error}, backend, key, data, deadline)
       when (error.category == :service and error.http_status == 503) or
              (error.category == :transport and is_nil(error.http_status) and
                 error.code in [:outcome_indeterminate, :econnreset, :epipe, :enetreset, :einval]) do
    left = deadline - System.monotonic_time(:millisecond)

    if left > 0 do
      :telemetry.execute([:gsmlg, :storage, :manifest_create_retry], %{count: 1}, %{})

      create_once(backend, key, data, left) == :ok or
        created_by_original?(backend, key, data, deadline)
    else
      false
    end
  end

  defp recover_create(_, _, _, _, _), do: false

  # A late original request can win the race and cause a 412.
  defp created_by_original?(backend, key, data, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    opts = [timeout: remaining, max_attempts: 1, skip_region_correction: true]
    remaining > 0 and get_manifest(backend, key, opts) == {:ok, data}
  end

  @doc "Lists every object, preserving exact keys and failing the whole scan on page errors."
  def list_objects(%{client: client, bucket: bucket}) do
    client
    |> ExStorageServiceSdk.pages("ListObjectsV2", %{"Bucket" => bucket})
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, page}, {:ok, pages} ->
        case decode_objects(page["Contents"] || []) do
          {:ok, objects} -> {:cont, {:ok, [objects | pages]}}
          error -> {:halt, error}
        end

      {:error, _} = error, _acc ->
        {:halt, error}
    end)
    |> case do
      {:ok, pages} -> {:ok, pages |> Enum.reverse() |> List.flatten()}
      error -> error
    end
  end

  @doc "Reads object details from the captured backend."
  def head_object(%{client: client, bucket: bucket}, key) do
    with {:ok, %{headers: headers}} <- ExStorageServiceSdk.head_object(client, bucket, key),
         headers <- Map.new(headers, fn {name, value} -> {String.downcase(name), value} end),
         {:ok, size} <- nonnegative_integer(headers["content-length"]) do
      {:ok,
       %{
         key: key,
         size: size,
         etag: headers["etag"],
         last_modified: headers["last-modified"],
         content_type: headers["content-type"] || "application/octet-stream",
         metadata:
           headers
           |> Enum.filter(fn {name, _} -> String.starts_with?(name, "x-amz-meta-") end)
           |> Map.new(fn {name, value} ->
             {String.replace_prefix(name, "x-amz-meta-", ""), value}
           end)
       }}
    end
  end

  defp backend_config(config) do
    config = Map.new(config)

    %{
      bucket: Map.get(config, :s3_bucket, "gsmlg-storage"),
      endpoint: Map.get(config, :s3_endpoint),
      region: Map.get(config, :s3_region, "us-east-1"),
      access: Map.get(config, :s3_access_key_id) || System.get_env("AWS_ACCESS_KEY_ID"),
      secret: Map.get(config, :s3_secret_access_key) || System.get_env("AWS_SECRET_ACCESS_KEY")
    }
  end

  defp backend_credentials(%{access: access}) when access in [nil, ""],
    do: {:error, :missing_s3_access_key_id}

  defp backend_credentials(%{secret: secret}) when secret in [nil, ""],
    do: {:error, :missing_s3_secret_access_key}

  defp backend_credentials(%{access: access, secret: secret}), do: {:ok, access, secret}

  defp fingerprint(config),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(config)) |> Base.url_encode64(padding: false)

  defp decode_objects(objects) do
    Enum.reduce_while(objects, {:ok, []}, fn object, {:ok, acc} ->
      with key when is_binary(key) and key != "" <- object["Key"],
           size when is_integer(size) and size >= 0 <- object["Size"],
           %DateTime{} = modified <- object["LastModified"] do
        entry = %{
          key: key,
          size: size,
          last_modified: DateTime.to_iso8601(modified),
          etag: object["ETag"],
          folder?: size == 0 and String.ends_with?(key, "/")
        }

        {:cont, {:ok, [entry | acc]}}
      else
        _ -> {:halt, {:error, :invalid_s3_list_response}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp nonnegative_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {size, ""} when size >= 0 -> {:ok, size}
      _ -> {:error, :invalid_s3_object_size}
    end
  end

  defp nonnegative_integer(_value), do: {:error, :invalid_s3_object_size}

  @doc "Creates a directory marker without overwriting an existing object's bytes."
  def put_folder_marker(%{client: client, bucket: bucket} = backend, key) do
    input = %{"ContentType" => "application/x-directory", "IfNoneMatch" => "*"}

    case ExStorageServiceSdk.put_object(client, bucket, key, "", input) do
      {:ok, _} ->
        :ok

      {:error, %Error{http_status: 412}} ->
        case head_object(backend, key) do
          {:ok, %{size: 0}} -> :ok
          {:ok, _} -> {:error, :folder_key_conflict}
          {:error, _} = error -> error
        end

      {:error, _} = error ->
        error
    end
  end

  @doc "Copies exact bytes and metadata without replacing a destination or changed source."
  def copy_object(%{client: client, bucket: bucket}, source, destination, etag)
      when is_binary(etag) and etag != "" do
    input = %{
      "CopySource" => %{"Bucket" => bucket, "Key" => source},
      "CopySourceIfMatch" => etag,
      "MetadataDirective" => "COPY",
      "TaggingDirective" => "COPY"
    }

    # The pinned S3 model has no CopyObject IfNoneMatch member; send it as a
    # signed request header on this call's config only.
    client = %{
      client
      | options:
          Map.update(
            client.options,
            :request_headers,
            [{"if-none-match", "*"}],
            &[{"if-none-match", "*"} | &1]
          )
    }

    case ExStorageServiceSdk.copy_object(client, bucket, destination, input) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def copy_object(_backend, _source, _destination, _etag),
    do: {:error, :missing_object_etag}

  @doc "Deletes only the object version observed by the folder operation."
  def delete_object(%{client: client, bucket: bucket}, key, etag)
      when is_binary(etag) and etag != "" do
    case ExStorageServiceSdk.delete_object(client, bucket, key, %{"IfMatch" => etag}) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def delete_object(_backend, _key, _etag), do: {:error, :missing_object_etag}

  @doc """
  Uploads an object to S3.
  Returns `:ok` or `{:error, reason}`.
  """
  def put_object(%{client: client, bucket: bucket}, key, data, content_type) do
    case ExStorageServiceSdk.put_object(client, bucket, key, data, %{
           "ContentType" => content_type
         }) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def put_object(bucket, key, data, content_type) do
    with {:ok, client} <- get_client(),
         do: put_object(%{client: client, bucket: bucket}, key, data, content_type)
  end

  @doc "Streams a file from a pinned descriptor in 64 KiB chunks, with at most 40 S3 parts."
  def put_file(bucket, key, path, content_type) do
    limit = Application.get_env(:gsmlg_storage, :max_file_size, 5 * 1024 * 1024 * 1024)

    UploadSource.with_file(
      path,
      Path.basename(path),
      limit,
      &put_source(bucket, key, &1, content_type)
    )
  end

  @doc false
  def put_source(backend, key, source, type, opts \\ [])

  def put_source(%{client: client, bucket: bucket} = backend, key, source, type, opts) do
    input = %{"Bucket" => bucket, "Key" => key, "ContentType" => type}
    # Only freshly allocated, private keys can be confirmed by their bytes.
    # Existing variants and arbitrary put_file keys may have prior versions.
    confirmation = if opts[:new_object], do: {backend, key, source}

    case source.parts do
      [part] ->
        result = send_part(client, "PutObject", input, source, part)
        confirm_payload(result, confirmation, :put_object)

      _ ->
        multipart_file(backend, key, source, type, confirmation)
    end
  end

  def put_source(bucket, key, source, type, opts) do
    with {:ok, client} <- get_client(),
         do: put_source(%{client: client, bucket: bucket}, key, source, type, opts)
  end

  defp send_part(client, operation, input, source, part) do
    opts = [
      body_source: UploadSource.stream(source, part),
      payload_hash: part.sha,
      content_length: part.size,
      return_response: true
    ]

    # UploadPart replaces one numbered part in the same upload. Its source
    # re-reads a fixed range and checks the original digest on every attempt.
    # A one-shot producer has already been spooled before this point.
    opts =
      if operation == "UploadPart" do
        Keyword.merge(opts,
          replayable: true,
          # Bound only a socket write that makes no progress. Preserve the
          # request deadline for slow readers and post-upload persistence.
          write_idle_timeout: min(client.write_idle_timeout || :infinity, 5_000),
          storage_part_number: input["PartNumber"],
          max_attempts: 3,
          overall_timeout: part_budget(client.timeout)
        )
      else
        opts
      end

    with {:ok, result, response} <-
           ExStorageServiceSdk.call(
             client,
             operation,
             Map.put(input, "ContentMD5", part.md5),
             opts
           ) do
      etag =
        result["ETag"] ||
          Enum.find_value(response.headers, fn {k, v} ->
            if String.downcase(k) == "etag", do: v
          end)

      {:ok, etag}
    end
  end

  # A stalled request can consume the entire per-attempt timeout. Reserve
  # time for two more attempts and the SDK's 1 s and 2 s backoff windows.
  defp part_budget(:infinity), do: :infinity
  defp part_budget(timeout), do: 3 * timeout + 3_000

  defp multipart_file(
         %{client: client, bucket: bucket} = backend,
         key,
         source,
         type,
         confirmation
       ) do
    with {:ok, %{"UploadId" => id}} when is_binary(id) and id != "" <-
           ExStorageServiceSdk.create_multipart_upload(client, bucket, key, %{
             "ContentType" => type
           }) do
      finish_multipart(backend, key, id, source, confirmation)
    else
      {:error, %Error{} = error} = result ->
        :telemetry.execute([:gsmlg, :storage, :multipart_create_error], %{count: 1}, %{
          category: error.category,
          status: error.http_status
        })

        result

      _ ->
        {:error, :invalid_s3_multipart_upload_id}
    end
  end

  defp finish_multipart(%{client: client, bucket: bucket}, key, id, source, confirmation) do
    input = %{"Bucket" => bucket, "Key" => key, "UploadId" => id}

    with {:ok, parts} <- upload_parts(client, input, source),
         result = complete_parts(client, bucket, key, id, parts, source.size),
         :ok <- confirm_payload(result, confirmation, :complete_multipart_upload) do
      :ok
    else
      # The server may still be publishing this object. An abort would race
      # completion. Incomplete uploads need an S3 expiry rule after a crash.
      {:error, %Error{code: :outcome_indeterminate}} = error ->
        error

      {:error, _} = error ->
        abort_multipart(client, bucket, key, id)
        error
    end
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      abort_multipart(client, bucket, key, id)
      :erlang.raise(kind, reason, stacktrace)
  end

  # The embedded store reads, verifies and assembles every part before it
  # can return the completion response. Keep this separate from upload idle
  # limits and preserve any non-default caller deadline.
  @doc false
  def completion_timeout(60_000, bytes) do
    gib = 1_073_741_824
    min(300_000, max(60_000, div(bytes * 60_000 + gib - 1, gib)))
  end

  def completion_timeout(timeout, _bytes), do: timeout

  defp complete_parts(client, bucket, key, id, parts, size) do
    timeout = completion_timeout(client.timeout, size)

    {elapsed, result} =
      :timer.tc(fn ->
        ExStorageServiceSdk.complete_multipart_upload(client, bucket, key, id, parts,
          timeout: timeout,
          max_attempts: 1
        )
      end)

    :telemetry.execute(
      [:gsmlg, :storage, :complete_multipart],
      %{duration_ms: div(elapsed, 1_000), bytes: size},
      %{result: elem(result, 0)}
    )

    result
  end

  # Only PUT and Complete can publish a payload. A lost CreateMultipartUpload
  # or UploadPart response must never be treated as a published object.
  defp confirm_payload({:ok, _}, _, _), do: :ok

  defp confirm_payload({:error, _} = error, {backend, key, source}, operation) do
    confirm_write(error, operation, fn -> payload_matches?(backend, key, source, operation) end)
  end

  defp confirm_payload({:error, _} = error, nil, _), do: error

  # A reset can arrive after the last byte. ESS can also return 500 during
  # multipart cleanup after publication, or a 2xx completion may have
  # unreadable XML or no ETag. Only probe writes with a verifiable intent.
  @unreadable_response [:invalid_xml, :xml_limit, :control_limit, :control_body_limit]

  defguardp unconfirmed_response(error, operation)
            when error.category == :protocol and
                   ((operation == :complete_multipart_upload and
                       error.code == :invalid_completion_result) or
                      (operation in [:put_object, :manifest, :complete_multipart_upload] and
                         error.code in @unreadable_response))

  @doc false
  def confirm_write({:error, %Error{} = error}, operation, probe)
      when error.code == :outcome_indeterminate or
             unconfirmed_response(error, operation) or
             (error.category == :transport and
                error.code in [:econnreset, :epipe, :enetreset, :einval]) or
             error.http_status in [500, 502, 503, 504] do
    confirmed = probe.()

    :telemetry.execute([:gsmlg, :storage, :write_confirmation], %{count: 1}, %{
      operation: operation,
      confirmed: confirmed
    })

    if confirmed do
      :ok
    else
      {:error, %{error | code: :outcome_indeterminate, retryable: false}}
    end
  end

  def confirm_write(result, _, _), do: result

  # A lost response can race publication. Retry only a transient failure
  # opening the payload stream or reading a bounded manifest. Never retry
  # after a conflicting value or after opening the payload sink.
  # Keep both failures so a mixed pair cannot authorize another creation.
  defp confirmation_reads(operation, timeout, read) do
    deadline = System.monotonic_time(:millisecond) + timeout
    delay = if operation == :manifest, do: 200, else: 1_000

    case read.(timeout) do
      {:error, %Error{http_status: status, category: category}} = error
      when status in [404, 500, 502, 503, 504] or (category == :transport and is_nil(status)) ->
        if deadline - System.monotonic_time(:millisecond) > delay do
          :telemetry.execute([:gsmlg, :storage, :confirmation_read_retry], %{delay_ms: delay}, %{
            operation: operation,
            status: status
          })

          Process.sleep(delay)
          left = deadline - System.monotonic_time(:millisecond)
          if left > 0, do: {error, read.(left)}, else: {nil, error}
        else
          {nil, error}
        end

      result ->
        {nil, result}
    end
  end

  # Compare the actual bytes to the digest pinned before the write. Never
  # trust length, client-supplied metadata or a multipart ETag alone.
  defp payload_matches?(backend, key, source, operation) do
    start = fn 200, _, nil -> :crypto.hash_init(:sha256) end
    write = fn hash, chunk -> {:ok, :crypto.hash_update(hash, chunk)} end

    case stream_object(backend, key, source.size, :full, start, write, confirm: operation) do
      {:ok, hash} -> Base.encode16(:crypto.hash_final(hash), case: :lower) == source.checksum
      _ -> false
    end
  catch
    # A failed probe is not evidence of a failed write. Preserve the
    # original SDK error so the caller does not compensate a late success.
    _, _ -> false
  end

  defp abort_multipart(client, bucket, key, id) do
    ExStorageServiceSdk.abort_multipart_upload(client, bucket, key, id)
  catch
    _, _ -> :ok
  end

  defp upload_parts(client, input, source) do
    client =
      case client.transport do
        ExStorageServiceSdk.Transport.HTTPFetch -> %{client | transport: PartTransport}
        _ -> client
      end

    source.parts
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {part, number}, {:ok, parts} ->
      request = Map.put(input, "PartNumber", number)

      {elapsed, result} =
        :timer.tc(fn -> send_part(client, "UploadPart", request, source, part) end)

      :telemetry.execute(
        [:gsmlg, :storage, :upload_part],
        %{duration_ms: div(elapsed, 1_000), bytes: part.size},
        %{number: number, result: elem(result, 0)}
      )

      case result do
        {:ok, etag} when is_binary(etag) and etag != "" ->
          {:cont, {:ok, [{number, etag} | parts]}}

        {:ok, _} ->
          {:halt, {:error, :invalid_s3_multipart_etag}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
  end

  @doc """
  Gets an object from S3.
  Returns `{:ok, binary}` or `{:error, reason}`.
  """
  def get_object(%{client: client, bucket: bucket}, key) do
    # TODO(upstream): gsmlg-dev/concord#98
    # ESS metadata reads can stall while validating a retained VSR log.
    read_object(client, bucket, key, %{})
  end

  def get_object(bucket, key) do
    with {:ok, client} <- get_client(), do: read_object(client, bucket, key, %{})
  end

  @doc """
  Gets an inclusive byte range from an object in S3.
  Returns `{:ok, binary}` or `{:error, reason}`.
  """
  @spec get_object_range(map() | String.t(), String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, binary()} | {:error, term()}
  def get_object_range(%{client: client, bucket: bucket}, key, first, last),
    do: read_object(client, bucket, key, %{"Range" => "bytes=#{first}-#{last}"})

  def get_object_range(bucket, key, first, last) do
    with {:ok, client} <- get_client(),
         do: read_object(client, bucket, key, %{"Range" => "bytes=#{first}-#{last}"})
  end

  @stream_options [timeout: :infinity, read_idle_timeout: 60_000]
  @confirmation_options [
    max_control_bytes: 1_048_576,
    timeout: 300_000,
    read_idle_timeout: 60_000,
    max_attempts: 1,
    skip_region_correction: true
  ]
  @resume_delays [150, 500]

  @doc """
  Streams one object or inclusive byte range against its manifest size.

  Starts the sink once, after validating S3's response. Each write must
  finish before the next chunk is acknowledged. Set `resume: true` for
  sinks with bounded state. After a transport disconnect, up to two
  conditional range requests can continue at the last acknowledged byte.
  """
  def stream_object(backend, key, size, range, start, write, opts \\ []) do
    # The SDK discards its reducer state on errors. Keep only the most recent
    # acknowledged sink and offset, private to the process running the sink.
    checkpoint = if opts[:resume], do: :ets.new(__MODULE__, [:private, :set])

    try do
      request = stream_request(size, range)
      stream = %{backend: backend, key: key, size: size, checkpoint: checkpoint, write: write}

      with {:ok, response, sink, etag} <- open_initial(stream, request, start, opts[:confirm]) do
        delays = if checkpoint, do: @resume_delays, else: []
        consume_stream(stream, request, response, sink, etag, delays)
      end
    after
      if checkpoint, do: :ets.delete(checkpoint)
    end
  end

  defp open_initial(stream, request, start, :complete_multipart_upload) do
    {_, result} =
      confirmation_reads(
        :complete_multipart_upload,
        @confirmation_options[:timeout],
        fn timeout ->
          opts = Keyword.put(@confirmation_options, :timeout, timeout)
          open_stream(stream, request, nil, start, opts)
        end
      )

    result
  end

  defp open_initial(stream, request, start, confirm) do
    options = if confirm, do: @confirmation_options, else: @stream_options
    open_stream(stream, request, nil, start, options)
  end

  defp stream_request(size, :full),
    do: %{input: %{}, status: 200, length: size, last: size - 1, content_range: nil}

  defp stream_request(size, {first, last}) when first >= 0 and first <= last and last < size do
    %{
      input: %{"Range" => "bytes=#{first}-#{last}"},
      status: 206,
      length: last - first + 1,
      last: last,
      content_range: "bytes #{first}-#{last}/#{size}"
    }
  end

  defp open_stream(
         %{backend: %{client: client, bucket: bucket}, key: key},
         request,
         etag,
         start,
         options \\ @stream_options
       ) do
    {input, opts} =
      if etag do
        {Map.put(request.input, "IfMatch", etag),
         [max_attempts: 1, skip_region_correction: true] ++ @stream_options}
      else
        {request.input, options}
      end

    with {:ok, response} <-
           ExStorageServiceSdk.get_object_stream(client, bucket, key, input, opts) do
      start_sink(client.transport, response, request, etag, start)
    end
  end

  # Until consume/4 takes ownership we must close on both rejection and exceptions.
  defp start_sink(transport, response, request, expected_etag, start) do
    with {:ok, headers} <- ExStorageServiceSdk.S3.Decoder.decode_headers("GetObject", response),
         true <-
           response.status == request.status and headers["ContentRange"] == request.content_range,
         true <- headers["ContentLength"] in [nil, request.length],
         etag <- resume_etag(response, request),
         true <- is_nil(expected_etag) or etag == expected_etag do
      {:ok, response, start.(request.status, request.length, request.content_range), etag}
    else
      _ ->
        transport.close(response)
        {:error, :invalid_s3_response}
    end
  catch
    kind, reason ->
      transport.close(response)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp resume_etag(response, request) do
    headers =
      Enum.group_by(response.headers, fn {name, _} -> String.downcase(name) end, &elem(&1, 1))

    with [etag] <- headers["etag"],
         true <- String.match?(etag, ~r/\A"[A-Za-z0-9.:_=-]{1,256}"\z/),
         true <- headers["content-length"] == [Integer.to_string(request.length)],
         true <- Map.get(headers, "content-range", []) == List.wrap(request.content_range) do
      etag
    else
      _ -> nil
    end
  end

  defp consume_stream(stream, request, response, sink, etag, delays) do
    transport = stream.backend.client.transport

    reducer = fn bytes, {acc, left} ->
      with {:ok, updated} <- write_chunk(bytes, acc, left, stream.write) do
        if stream.checkpoint, do: :ets.insert(stream.checkpoint, {:progress, updated})
        {:ok, updated}
      end
    end

    case transport.consume(response, {sink, request.length}, reducer, timeout: 60_000) do
      {:ok, {acc, 0}, _} ->
        {:ok, acc}

      {:ok, {acc, _}, _} ->
        {:interrupted, :short_body, acc}

      {:error, reason} ->
        latest = progress(stream.checkpoint, {sink, request.length})
        interrupted(stream, request, reason, latest, etag, delays)
    end
  end

  defp progress(nil, initial), do: initial
  defp progress(table, initial), do: :ets.lookup_element(table, :progress, 2, initial)

  # The initial GET can close after sending validated headers but before
  # the first byte. A conditional retry at the same offset consumes one of
  # the two slots. A continuation must make progress to use another slot.
  defp interrupted(
         stream,
         request,
         %Error{category: :transport, code: :closed},
         {acc, left},
         etag,
         [delay | rest] = delays
       )
       when is_binary(etag) and left > 0 and
              (left < request.length or delays == @resume_delays) do
    first = request.last - left + 1
    remaining = stream_request(stream.size, {first, request.last})
    # Spread reconnects after a burst of simultaneous disconnects.
    wait = delay + :rand.uniform(delay)
    :telemetry.execute([:gsmlg, :storage, :read_resume], %{count: 1, delay_ms: wait}, %{})
    Process.sleep(wait)

    with {:ok, response, ^acc, ^etag} <-
           open_stream(stream, remaining, etag, fn _, _, _ -> acc end) do
      consume_stream(stream, remaining, response, acc, etag, rest)
    else
      {:error, reason} -> {:interrupted, reason, acc}
    end
  end

  defp interrupted(_, _, %Error{code: :sink_closed}, {acc, _}, _, _),
    do: {:interrupted, :closed, acc}

  defp interrupted(_, _, reason, {acc, _}, _, _), do: {:interrupted, reason, acc}

  defp write_chunk(bytes, acc, left, write) when byte_size(bytes) <= left do
    case write.(acc, bytes) do
      {:ok, next} -> {:ok, {next, left - byte_size(bytes)}}
      {:error, _} -> {:error, Error.new(:interrupted, "Download sink closed", code: :sink_closed)}
    end
  end

  defp write_chunk(_, _, _, _),
    do: {:error, Error.new(:protocol, "Object exceeds expected length", code: :long_body)}

  # The SDK retries opening a GET, but the body is consumed after it returns.
  # No manifest bytes have reached the caller. Discard the partial generation
  # and allow one fresh GET, without changing payload or cleanup reads.
  @doc false
  def read_catalog_manifest(%{client: client, bucket: bucket}, key) do
    started = System.monotonic_time(:millisecond)

    with {:ok, response} <- ExStorageServiceSdk.get_object_stream(client, bucket, key) do
      case consume_object(client, response) do
        {:error, %Error{category: :transport, code: reason}} = error
        when reason in [:closed, :econnreset, :enetreset, :epipe] ->
          retry_catalog_read(client, bucket, key, started, error)

        result ->
          result
      end
    end
  end

  defp retry_catalog_read(client, bucket, key, started, error) do
    delay = 150
    deadline = started + min(client.timeout, 60_000)

    with true <- deadline - System.monotonic_time(:millisecond) > delay,
         :ok <- Process.sleep(delay),
         left when left > 0 <- deadline - System.monotonic_time(:millisecond) do
      :telemetry.execute([:gsmlg, :storage, :catalog_read_retry], %{delay_ms: delay}, %{})
      opts = [timeout: left, max_attempts: 1, skip_region_correction: true]
      read_object(client, bucket, key, %{}, opts)
    else
      _ -> error
    end
  end

  # Upload limits do not bound existing objects or internal catalog metadata.
  # Consume the SDK stream to preserve full reads above its 8 MiB buffer default.
  defp read_object(client, bucket, key, input, opts \\ []) do
    with {:ok, response} <-
           ExStorageServiceSdk.get_object_stream(client, bucket, key, input, opts),
         do: consume_object(client, response)
  end

  defp consume_object(client, response) do
    case ExStorageServiceSdk.S3.Decoder.decode_headers("GetObject", response) do
      {:ok, _metadata} ->
        with {:ok, chunks, _metadata} <-
               client.transport.consume(response, [], &{:ok, [&1 | &2]}, []) do
          {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
        end

      {:error, _} = error ->
        client.transport.close(response)
        error
    end
  end

  @doc """
  Deletes an object from S3.
  Returns `:ok` or `{:error, reason}`.
  """
  def delete_object(%{client: client, bucket: bucket}, key) do
    case ExStorageServiceSdk.delete_object(client, bucket, key) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def delete_object(bucket, key) do
    with {:ok, client} <- get_client() do
      case ExStorageServiceSdk.delete_object(client, bucket, key) do
        {:ok, _} ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to delete S3 object #{bucket}/#{key}: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp get_client do
    with {:ok, backend} <- capture_backend(), do: {:ok, backend.client}
  end

  defp endpoint(%{endpoint: endpoint, region: region}) when endpoint in [nil, ""],
    do: {:ok, "https://s3.#{region}.amazonaws.com"}

  defp endpoint(%{endpoint: endpoint_url}) do
    with {:ok, uri} <- parse_endpoint(endpoint_url),
         do: {:ok, URI.to_string(%{uri | path: nil})}
  end

  defp parse_endpoint(endpoint_url) when is_binary(endpoint_url) do
    case URI.parse(endpoint_url) do
      %URI{
        scheme: scheme,
        host: host,
        port: port,
        path: path,
        userinfo: nil,
        query: nil,
        fragment: nil
      } = uri
      when scheme in ["http", "https"] and is_binary(host) and host != "" and
             is_integer(port) and path in [nil, "", "/"] ->
        {:ok, uri}

      _uri ->
        {:error, {:invalid_s3_endpoint, endpoint_url}}
    end
  rescue
    URI.Error -> {:error, {:invalid_s3_endpoint, endpoint_url}}
  end

  defp parse_endpoint(endpoint_url), do: {:error, {:invalid_s3_endpoint, endpoint_url}}
end
