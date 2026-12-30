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
  def get_manifest(%{client: client, bucket: bucket}, key) do
    case ExStorageServiceSdk.get_object(client, bucket, key, %{}, max_body_bytes: 1_048_576) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, _} -> {:error, :invalid_storage_manifest}
      {:error, _} = error -> error
    end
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
  def put_source(%{client: client, bucket: bucket}, key, source, type) do
    input = %{"Bucket" => bucket, "Key" => key, "ContentType" => type}

    case source.parts do
      [part] ->
        with {:ok, _} <- send_part(client, "PutObject", input, source, part), do: :ok

      _ ->
        multipart_file(client, bucket, key, source, type)
    end
  end

  def put_source(bucket, key, source, type) do
    with {:ok, client} <- get_client(),
         do: put_source(%{client: client, bucket: bucket}, key, source, type)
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

  defp multipart_file(client, bucket, key, source, type) do
    with {:ok, %{"UploadId" => id}} when is_binary(id) and id != "" <-
           ExStorageServiceSdk.create_multipart_upload(client, bucket, key, %{
             "ContentType" => type
           }) do
      finish_multipart(client, bucket, key, id, source)
    else
      {:ok, _} -> {:error, :invalid_s3_multipart_upload_id}
      {:error, _} = error -> error
    end
  end

  defp finish_multipart(client, bucket, key, id, source) do
    input = %{"Bucket" => bucket, "Key" => key, "UploadId" => id}

    with {:ok, parts} <- upload_parts(client, input, source),
         {:ok, _} <- ExStorageServiceSdk.complete_multipart_upload(client, bucket, key, id, parts) do
      :ok
    else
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

  defp abort_multipart(client, bucket, key, id) do
    ExStorageServiceSdk.abort_multipart_upload(client, bucket, key, id)
  catch
    _, _ -> :ok
  end

  defp upload_parts(client, input, source) do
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

      with {:ok, response, sink, etag} <- open_stream(stream, request, nil, start) do
        consume_stream(stream, request, response, sink, etag, @resume_delays)
      end
    after
      if checkpoint, do: :ets.delete(checkpoint)
    end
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

  defp open_stream(%{backend: %{client: client, bucket: bucket}, key: key}, request, etag, start) do
    {input, opts} =
      if etag do
        {Map.put(request.input, "IfMatch", etag),
         [max_attempts: 1, skip_region_correction: true] ++ @stream_options}
      else
        {request.input, @stream_options}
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

  defp interrupted(
         stream,
         request,
         %Error{category: :transport, code: :closed},
         {acc, left},
         etag,
         [delay | rest]
       )
       when is_binary(etag) and left > 0 and left < request.length do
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

  # Upload limits do not bound existing objects or internal catalog metadata.
  # Consume the SDK stream to preserve full reads above its 8 MiB buffer default.
  defp read_object(client, bucket, key, input) do
    with {:ok, response} <- ExStorageServiceSdk.get_object_stream(client, bucket, key, input) do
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
