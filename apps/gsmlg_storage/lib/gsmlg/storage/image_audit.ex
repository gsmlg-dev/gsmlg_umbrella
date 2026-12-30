defmodule GSMLG.Storage.ImageAudit do
  @moduledoc """
  Read-only, paginated checks of active image manifests on a captured S3 backend.
  Emits redacted findings and page checkpoints without retaining a bucket inventory.
  """

  alias GSMLG.Storage.{Catalog, ContentType, S3Client}
  alias Plug.Crypto.MessageEncryptor

  @prefix ".gsmlg-storage/objects/"
  @defaults [page_size: 100, pause_ms: 50, max_pages: nil, resume: nil, verify_all: false]
  @counts %{skipped: 0, screened: 0, verified: 0, risk: 0, damaged: 0, missing: 0, unknown: 0}

  @doc """
  Calls `emit` synchronously for each finding and completed page.
  Set `:verify_all` to hash originals even if their metadata is consistent.
  Counts cover only this invocation. Resume with the last emitted cursor on interruption.
  """
  def scan(backend, emit, opts \\ []) do
    with {:ok, options} <- options(opts),
         key = cursor_key(backend, options.verify_all),
         {:ok, input} <- listing(backend, options, key) do
      backend.client
      |> ExStorageServiceSdk.pages("ListObjectsV2", input)
      |> Stream.with_index(1)
      |> Enum.reduce_while({:ok, @counts}, fn
        {{:ok, page}, index}, {:ok, counts} ->
          counts =
            Enum.reduce(page["Contents"] || [], counts, fn object, counts ->
              if options.pause_ms > 0, do: Process.sleep(options.pause_ms)
              audit(backend, object["Key"], options.verify_all, emit, counts)
            end)

          cursor = checkpoint(page, key)
          emit.(%{event: :page, pages: index, counts: counts, resume: cursor})
          action = if index == options.max_pages, do: :halt, else: :cont
          {action, {:ok, counts}}

        {{:error, _}, _index}, _ ->
          {:halt, {:error, :listing_failed}}
      end)
    end
  end

  # Catalog.fetch/2 validates the schema and identity. Its default client has
  # unbounded full reads, so restrict the metadata payload before decoding JSON.
  @doc false
  def get_object(%{client: client, bucket: bucket}, @prefix <> _ = key) do
    case ExStorageServiceSdk.get_object(client, bucket, key, %{}, max_body_bytes: 1_048_576) do
      {:ok, %{body: bytes, status: 200}} -> {:ok, bytes}
      _ -> {:error, :manifest_unavailable}
    end
  end

  defp options(opts) do
    with {:ok, opts} <- Keyword.validate(opts, @defaults),
         true <- opts[:page_size] in 1..1_000 and opts[:pause_ms] in 0..60_000,
         true <-
           is_nil(opts[:max_pages]) or (is_integer(opts[:max_pages]) and opts[:max_pages] > 0),
         true <- is_boolean(opts[:verify_all]) do
      {:ok, Map.new(opts)}
    else
      _ -> {:error, :invalid_options}
    end
  end

  # Provider tokens can contain object names. Bind opaque checkpoints to
  # the captured credentials, bucket, endpoint and verification policy.
  defp cursor_key(backend, verify_all) do
    :crypto.mac(:hmac, :sha256, backend.client.secret_access_key, [
      "gsmlg-storage/image-audit/v1/",
      backend.id,
      to_string(verify_all)
    ])
  end

  defp listing(backend, options, key) do
    request = %{"Bucket" => backend.bucket, "Prefix" => @prefix, "MaxKeys" => options.page_size}

    case options.resume do
      nil ->
        {:ok, request}

      "XCP." <> _ = cursor when byte_size(cursor) <= 32_768 ->
        case MessageEncryptor.decrypt(cursor, key, "") do
          {:ok, token} -> {:ok, Map.put(request, "ContinuationToken", token)}
          :error -> {:error, :invalid_resume}
        end

      _ ->
        {:error, :invalid_resume}
    end
  end

  defp checkpoint(%{"IsTruncated" => true, "NextContinuationToken" => token}, key),
    do: MessageEncryptor.encrypt(token, key, "")

  defp checkpoint(_page, _key), do: nil

  defp audit(backend, key, verify_all, emit, counts) do
    {result, evidence} =
      with @prefix <> name <- key,
           <<id::binary-size(36), ".json">> <- name,
           {:ok, ^id} <- Ecto.UUID.cast(id),
           {:ok, file} <- Catalog.fetch(id, backend: backend, client: __MODULE__) do
        if file.status == "active" and ContentType.image?(file.content_type),
          do: inspect_original(backend, file, verify_all),
          else: {:skipped, []}
      else
        _ -> {:unknown, [:manifest_unavailable]}
      end

    if result in [:risk, :missing, :damaged, :unknown] do
      ref = :crypto.hash(:sha256, key || "") |> Base.encode16(case: :lower)
      emit.(%{event: :finding, ref: ref, result: result, evidence: evidence})
    end

    Map.update!(counts, result, &(&1 + 1))
  end

  defp inspect_original(backend, file, verify_all) do
    collision = Enum.any?(file.variants || %{}, fn {_, v} -> v["s3_key"] == file.s3_key end)
    clues = if collision, do: [:shared_key], else: []

    case S3Client.head_object(backend, file.s3_key) do
      {:ok, head} ->
        evidence =
          [
            legacy_key: Path.extname(file.s3_key) in ["", "."],
            size_mismatch: file.size != head.size,
            mime_mismatch: file.content_type != head.content_type
          ]
          |> Enum.filter(&elem(&1, 1))
          |> Keyword.keys()

        verify(backend, file, head.size, clues ++ evidence, verify_all)

      {:error, %ExStorageServiceSdk.Error{http_status: 404}} ->
        {:missing, [:not_found | clues]}

      {:error, _} ->
        {:unknown, [:head_failed | clues]}
    end
  end

  defp verify(backend, file, size, evidence, verify_all) do
    cond do
      not String.match?(file.checksum || "", ~r/\A[0-9a-fA-F]{64}\z/) ->
        {:unknown, [:no_checksum | evidence]}

      evidence == [] and not verify_all ->
        {:screened, []}

      true ->
        hash_original(backend, file, size, evidence)
    end
  end

  defp hash_original(backend, file, size, evidence) do
    start = fn _, _, _ -> :crypto.hash_init(:sha256) end
    write = fn hash, bytes -> {:ok, :crypto.hash_update(hash, bytes)} end

    case S3Client.stream_object(backend, file.s3_key, size, :full, start, write, resume: true) do
      {:ok, hash} ->
        digest = :crypto.hash_final(hash) |> Base.encode16(case: :lower)

        cond do
          digest != String.downcase(file.checksum) -> {:damaged, [:checksum_mismatch | evidence]}
          evidence != [] -> {:risk, [:checksum_match | evidence]}
          true -> {:verified, []}
        end

      _ ->
        {:unknown, [:read_failed | evidence]}
    end
  end
end
