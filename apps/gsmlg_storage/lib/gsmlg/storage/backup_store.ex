defmodule GSMLG.Storage.BackupStore do
  @moduledoc "Immutable, checksum-addressed S3 objects under an explicitly configured backup prefix."

  alias ExStorageServiceSdk, as: S3
  alias ExStorageServiceSdk.S3.Retry
  alias GSMLG.Storage.S3Client

  @block_size 8 * 1024 * 1024
  @manifest_limit 32 * 1024 * 1024

  def block_size, do: @block_size
  def digest(data), do: Base.encode16(:crypto.hash(:sha256, data), case: :lower)

  def valid_digest?(value),
    do: is_binary(value) and byte_size(value) == 64 and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  def open(%{backup_bucket: bucket} = settings) when is_binary(bucket) and bucket != "" do
    region = settings.backup_region

    endpoint =
      case settings.backup_endpoint do
        "" -> "https://s3.#{region}.amazonaws.com"
        url -> url
      end

    with {:ok, access} when access != "" <-
           System.fetch_env("GAO_KNOWLEDGE_BACKUP_ACCESS_KEY_ID"),
         {:ok, secret} when secret != "" <-
           System.fetch_env("GAO_KNOWLEDGE_BACKUP_SECRET_ACCESS_KEY"),
         {:ok, client} <-
           S3Client.new(
             endpoint: endpoint,
             region: region,
             access_key_id: access,
             secret_access_key: secret,
             session_token: System.get_env("GAO_KNOWLEDGE_BACKUP_SESSION_TOKEN")
           ) do
      {:ok, %{bucket: bucket, prefix: settings.backup_prefix, client: client}}
    else
      _ -> {:error, :invalid_backup_credentials}
    end
  end

  def open(_), do: {:error, :backup_not_configured}

  def list(store) do
    prefix = store.prefix <> "/v1/manifests/"

    store.client
    |> S3.pages("ListObjectsV2", %{"Bucket" => store.bucket, "Prefix" => prefix})
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, page}, {:ok, ids} ->
        found =
          for %{
                "Key" => <<^prefix::binary-size(byte_size(prefix)), id::binary-size(64), ".json">>
              } = item <- page["Contents"] || [],
              valid_digest?(id),
              do: {to_string(item["LastModified"]), id}

        {:cont, {:ok, found ++ ids}}

      {:error, reason}, _ ->
        {:halt, failure(reason)}
    end)
    |> case do
      {:ok, entries} -> {:ok, entries |> Enum.sort(:desc) |> Enum.map(&elem(&1, 1))}
      error -> error
    end
  end

  def put_block(store, data) when byte_size(data) <= @block_size,
    do: store_verified(store, :block, data)

  def put_manifest(store, data) when byte_size(data) <= @manifest_limit,
    do: store_verified(store, :manifest, data)

  def put_manifest(_, _), do: {:error, :manifest_too_large}

  def get(store, kind, id) do
    if valid_digest?(id) do
      limit = if kind == :block, do: @block_size, else: @manifest_limit

      case read_object(store, kind, id, limit) do
        {:ok, %{body: data}} ->
          if digest(data) == id, do: {:ok, data}, else: {:error, :checksum_mismatch}

        {:error, %{code: :body_too_large}} ->
          {:error, :checksum_mismatch}

        {:error, reason} ->
          failure(reason)
      end
    else
      {:error, :invalid_backup_id}
    end
  end

  # get_object/5 normally retries only through the response headers. A dropped
  # body is safe to restart here because nothing has been delivered to a reader
  # yet. Keep a single attempt budget for both headers and body.
  defp read_object(store, kind, id, limit) do
    opts = [
      max_attempts: 5,
      overall_timeout: store.client.timeout,
      coordinator: store.client.coordinator
    ]

    Retry.run("GetObject", opts, fn attempt, remaining ->
      S3.get_object(store.client, store.bucket, key(store, kind, id), %{},
        max_body_bytes: limit,
        max_attempts: 1,
        overall_timeout: remaining
      )
      |> report_error(:get, kind, attempt)
    end)
  end

  defp store_verified(store, kind, data) do
    id = digest(data)

    case get(store, kind, id) do
      {:ok, ^data} ->
        {:ok, id}

      {:error, {:backup_s3, 404}} ->
        type = if kind == :manifest, do: "application/json", else: "application/octet-stream"
        opts = %{"ContentType" => type, "IfNoneMatch" => "*"}

        create(store, kind, id, data, opts, 0)

      {:error, _} = error ->
        error

      _ ->
        {:error, :checksum_mismatch}
    end
  end

  # The SDK retries reads, but ordinary PUTs are not replayable. These PUTs
  # always carry a create-only precondition and are verified by digest on GET.
  defp create(store, kind, id, data, opts, attempt) do
    store.client
    |> S3.put_object(store.bucket, key(store, kind, id), data, opts, max_attempts: 1)
    |> report_error(:put, kind, attempt + 1)
    |> case do
      {:ok, _} ->
        verify_write(store, kind, id, data)

      {:error, %{http_status: 412}} ->
        verify_write(store, kind, id, data)

      # The server may have committed before the connection went away. Only
      # a byte-for-byte readback can turn this into success. Never replay it.
      {:error, %{code: :outcome_indeterminate} = reason} ->
        case verify_write(store, kind, id, data) do
          {:error, {:backup_s3, 404}} -> failure(reason)
          result -> result
        end

      {:error, %{http_status: status}} when status in [429, 500, 502, 503, 504] and attempt < 4 ->
        :telemetry.execute([:gsmlg, :gao_knowledge, :backup_retry], %{count: 1}, %{status: status})

        Process.sleep(1000 * Integer.pow(2, attempt))
        create(store, kind, id, data, opts, attempt + 1)

      {:error, reason} ->
        failure(reason)
    end
  end

  defp verify_write(store, kind, id, data) do
    case get(store, kind, id) do
      {:ok, ^data} -> {:ok, id}
      {:ok, _} -> {:error, :checksum_mismatch}
      error -> error
    end
  end

  defp report_error({:error, %S3.Error{} = error} = result, operation, kind, attempt) do
    # Service error codes may come from an untrusted response. Report only
    # the SDK's atom codes and the status, never response text or object keys.
    :telemetry.execute([:gsmlg, :gao_knowledge, :backup_request_error], %{attempt: attempt}, %{
      operation: operation,
      kind: kind,
      category: error.category,
      status: error.http_status,
      code: if(is_atom(error.code), do: error.code)
    })

    result
  end

  defp report_error(result, _, _, _), do: result

  defp key(store, :block, id), do: "#{store.prefix}/v1/blocks/#{id}"
  defp key(store, :manifest, id), do: "#{store.prefix}/v1/manifests/#{id}.json"

  # Never persist transport request headers, credentials or response bodies in a job report.
  defp failure(%{http_status: status}) when is_integer(status), do: {:error, {:backup_s3, status}}
  defp failure(_), do: {:error, :backup_unavailable}
end
