defmodule GSMLG.Storage.EmbeddedESS do
  @moduledoc """
  Strong revisions and recoverable writes for the pinned embedded ESS store.

  The captured context follows one configured standalone store. This module
  reads version-coupled metadata and delegates content mutations to ESS.
  """

  alias Concord.KV
  alias ExStorageService.{Context, Metadata, ObjectService}
  alias ExStorageService.BlobStore.Source
  alias ExStorageService.Metadata.{BucketLifecycle, Keys, ObjectCommit}
  alias ExStorageService.Storage.Versioning
  alias ExStorageService.Metadata.Backend.Concord, as: Backend

  @enforce_keys [:backend_id, :bucket, :context]
  defstruct @enforce_keys

  @linear [consistency: :linearizable]
  @selection_attempts 4
  @preserved_attributes ~w(cache_control content_disposition content_encoding content_language
                           expires storage_class system_headers tags)a
  @uncertain_reasons ~w(compare_retry_exhausted cluster_not_ready no_leader timeout unknown
                          unknown_transaction_outcome metadata_quorum_unavailable)a

  @doc "Captures the validated ESS context for the configured backend and bucket."
  def capture(backend_id, bucket) when is_binary(backend_id) and is_binary(bucket) do
    with {:ok, context} <- Context.default() do
      {:ok, %__MODULE__{backend_id: backend_id, bucket: bucket, context: context}}
    end
  end

  @doc "Reads the current bucket generation with linearizable consistency."
  def generation(%__MODULE__{bucket: bucket}) do
    # ESS exposes no bucket key builder and Metadata.get_bucket/1 does
    # not accept consistency options. Keep the pinned key layout here.
    case Backend.get("bucket:#{bucket}", @linear) do
      {:ok, %{value: record}} -> {:ok, BucketLifecycle.generation(record)}
      {:ok, nil} -> {:error, :bucket_not_found}
      {:error, _} = error -> error
    end
  end

  @doc "Captures the bucket generation and mutation revision for a multi-page listing."
  def listing_revision(%__MODULE__{bucket: bucket}) do
    case Backend.get("bucket:#{bucket}", @linear) do
      {:ok, %{value: record, mod_revision: revision}} ->
        {:ok, {BucketLifecycle.generation(record), revision}}

      {:ok, nil} ->
        {:error, :bucket_not_found}

      {:error, _} = error ->
        error
    end
  end

  @doc "Returns current object attributes and the revision of the actual head."
  def head(%__MODULE__{} = backend, key) do
    select_current(backend, key, nil, &{:ok, &1}, @selection_attempts)
  end

  def enable_versioning(backend, generation),
    do: Versioning.set_versioning(backend.bucket, :enabled, bucket_generation: generation)

  def versions(backend, key) do
    with {:ok, state} <- Versioning.fetch_versioning(backend.bucket),
         {:ok, rows} <- ObjectCommit.list_versions(backend.bucket, key, @linear) do
      {:ok, state, Enum.reject(rows, & &1.is_delete_marker)}
    end
  end

  @doc "Re-publishes a retained version under the current head's CAS without loading its bytes."
  def restore_version(backend, current, version) do
    with {:ok, :enabled} <- Versioning.fetch_versioning(backend.bucket),
         {:ok, old} <-
           select_version(
             backend,
             current.key,
             current.bucket_generation,
             current.head_revision,
             version.version_id
           ),
         true <- old.digest == version.content_hash,
         replacement = prepare_replace(old, <<>>, Ecto.UUID.generate()),
         {:ok, write} <- prepare_publish(old, replacement) do
      commit(backend, write)
    else
      {:ok, _} -> {:error, :versioning_disabled}
      false -> {:error, :version_unavailable}
      {:error, _} = error -> error
    end
  end

  @doc "Confirms an absent head and captures the ESS deletion revision for the journal."
  def deletion_revision(backend, key, generation) do
    with {:ok, record} <- Backend.get(Keys.object_head(backend.bucket, key), @linear),
         :ok <- verify_generation(backend, generation) do
      case record do
        nil ->
          {:ok, nil}

        %{value: head, mod_revision: revision} ->
          case visible_version(head) do
            {:error, :not_found} -> {:ok, revision}
            {:ok, _} -> {:error, :head_changed}
            error -> error
          end
      end
    end
  end

  @doc "Checks that an exact S3 version is still selectable without materializing its bytes."
  def available(backend, key, %{} = revision) do
    with {:ok, _snapshot} <- read(backend, key, revision, :metadata_only), do: :ok
  end

  @doc "Reads bounded bytes from the current head or a previously selected revision."
  def read(backend, key, revision \\ nil, max_bytes \\ :infinity)

  def read(%__MODULE__{} = backend, key, nil, max_bytes) do
    select_current(backend, key, nil, &read_bytes(backend, &1, max_bytes), @selection_attempts)
  end

  def read(
        %__MODULE__{backend_id: id, bucket: bucket} = backend,
        key,
        %{backend_id: id, bucket: bucket, key: key, version_id: "null"} = revision,
        max_bytes
      ) do
    select_current(
      backend,
      key,
      revision,
      &read_revision(backend, &1, revision, max_bytes),
      @selection_attempts
    )
    |> unavailable_version()
    |> retained_null(backend, key, revision, max_bytes)
  end

  def read(
        %__MODULE__{backend_id: id, bucket: bucket} = backend,
        key,
        %{
          backend_id: id,
          bucket: bucket,
          key: key,
          bucket_generation: generation,
          head_revision: head_revision,
          version_id: version_id
        } = revision,
        max_bytes
      )
      when is_binary(version_id) do
    with :ok <- verify_generation(backend, generation),
         {:ok, snapshot} <- select_version(backend, key, generation, head_revision, version_id),
         {:ok, selected} <- read_revision(backend, snapshot, revision, max_bytes),
         :ok <- verify_generation(backend, generation) do
      {:ok, selected}
    end
    |> unavailable_version()
  end

  def read(%__MODULE__{}, _key, _revision, _max_bytes), do: {:error, :version_unavailable}

  @doc "Pages exact keys from a single captured bucket generation."
  def list_page(backend, prefix, cursor \\ nil, limit \\ 1_000) do
    with {:ok, page} <- list_objects_page(backend, prefix, cursor, limit) do
      {:ok,
       %{
         keys: Enum.map(page.objects, &elem(&1, 0)),
         next_cursor: page.next_cursor,
         bucket_generation: page.bucket_generation
       }}
    end
  end

  @doc "Pages exact keys and their current object metadata from a single bucket generation."
  def list_objects_page(%__MODULE__{} = backend, prefix, cursor, limit)
      when is_binary(prefix) and (is_nil(cursor) or is_binary(cursor)) and limit in 1..1_000 do
    with {:ok, generation} <- generation(backend),
         {:ok, page} <-
           Metadata.list_objects(backend.bucket,
             backend: Backend,
             consistency: :linearizable,
             bucket_generation: generation,
             prefix: prefix,
             continuation_token: cursor,
             max_keys: limit
           ),
         :ok <- verify_generation(backend, generation) do
      {:ok,
       %{
         objects: page.keys,
         next_cursor: page.next_continuation_token,
         bucket_generation: generation
       }}
    end
  end

  @doc "Freezes the request values required to retry a conditional replacement."
  def prepare_replace(snapshot, bytes, operation_id) do
    snapshot
    |> Map.take([
      :backend_id,
      :bucket,
      :bucket_generation,
      :key,
      :content_type,
      :metadata,
      :attributes
    ])
    |> prepare(bytes, operation_id, {:replace, snapshot.head_revision})
  end

  @doc "Freezes a create-only operation for the specified bucket generation."
  def prepare_create(%__MODULE__{} = backend, generation, key, bytes, content_type, operation_id) do
    %{
      backend_id: backend.backend_id,
      bucket: backend.bucket,
      bucket_generation: generation,
      key: key,
      content_type: content_type,
      metadata: %{},
      attributes: %{}
    }
    |> prepare(bytes, operation_id, :create)
  end

  @doc "Freezes a revision-checked deletion for recoverable publication."
  def prepare_delete(snapshot, operation_id) do
    snapshot
    |> prepare_replace(<<>>, operation_id)
    |> Map.delete(:bytes)
    |> Map.put(:kind, :delete)
  end

  @doc "Binds a conditional publication to the immutable bytes of a staged object."
  def prepare_publish(
        %{
          backend_id: id,
          bucket: bucket,
          bucket_generation: generation,
          digest: digest,
          size: size
        },
        %{backend_id: id, bucket: bucket, bucket_generation: generation} = target
      )
      when is_binary(digest) and byte_size(digest) == 64 and is_integer(size) and size >= 0 do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, digest) do
      {:ok,
       target
       |> Map.delete(:bytes)
       |> Map.put(:kind, :publish)
       |> Map.put(:source, %{content_hash: digest, size: size})}
    else
      {:error, :invalid_source_digest}
    end
  end

  def prepare_publish(_source, _target), do: {:error, :invalid_source}

  @doc "Commits or retries a previously persisted operation through ESS ObjectService."
  def commit(%__MODULE__{backend_id: id, bucket: bucket} = backend, operation) do
    case operation do
      %{backend_id: ^id, bucket: ^bucket} -> submit(backend, operation)
      %{} -> {:error, :backend_changed}
    end
  end

  @doc "Copies a selected immutable source to an absent object in the same bucket."
  def copy(%__MODULE__{backend_id: id, bucket: bucket} = backend, snapshot, destination) do
    with %{backend_id: ^id, bucket: ^bucket} <- snapshot,
         :ok <- verify_generation(backend, snapshot.bucket_generation) do
      metadata =
        Map.merge(snapshot.attributes, %{
          content_hash: snapshot.digest,
          size: snapshot.size,
          content_type: snapshot.content_type,
          metadata: snapshot.metadata,
          user_metadata: snapshot.metadata
        })

      opts =
        backend
        |> object_opts(snapshot.bucket_generation)
        |> Keyword.put(:source_metadata, metadata)
        |> Keyword.update!(:metadata_opts, &Keyword.put(&1, :if_none_match, "*"))

      ObjectService.copy(bucket, snapshot.key, bucket, destination, opts)
      |> mutation_result()
    else
      %{} -> {:error, :backend_changed}
      {:error, _} = error -> mutation_result(error)
    end
  end

  @doc "Deletes the observed current object only if its head revision is still current."
  def delete(%__MODULE__{backend_id: id, bucket: bucket} = backend, snapshot) do
    case snapshot do
      %{backend_id: ^id, bucket: ^bucket, head_revision: revision} ->
        opts =
          backend
          |> object_opts(snapshot.bucket_generation)
          |> Keyword.update!(:metadata_opts, &Keyword.put(&1, :if_head_revision, revision))

        ObjectService.delete(bucket, snapshot.key, nil, opts)
        |> mutation_result()

      %{} ->
        {:error, :backend_changed}
    end
  end

  @doc "Resolves a known operation ID to its original commit receipt."
  def resolve_operation(%__MODULE__{}, operation_id) when is_binary(operation_id) do
    # ESS puts the receipt and head in one Concord transaction.  Concord puts
    # share a transaction revision, and create_revision survives outbox updates.
    # An independent head read must match this revision before reusing a token.
    case KV.get(Keys.outbox(operation_id), metadata: true, consistency: :linearizable) do
      {:ok,
       %KV.Record{
         create_revision: revision,
         value: %{result: %{operation_id: ^operation_id, version_id: version_id, kind: kind}}
       }}
      when kind in [:put, :delete_marker, :deleted] ->
        {:ok, %{operation_id: operation_id, version_id: version_id, head_revision: revision}}

      {:error, :not_found} ->
        {:error, :operation_pending}

      {:ok, nil} ->
        {:error, :operation_pending}

      {:ok, %KV.Record{}} ->
        {:error, :invalid_operation_record}

      {:error, _} = error ->
        error
    end
  end

  # A versioned PUT can retain the pre-versioning null object. Unlike a
  # generated version id, "null" can be reused. Fence the actual version row
  # by its original commit revision on both sides of the read to reject ABA.
  defp retained_null({:error, :version_unavailable}, backend, key, revision, limit) do
    version_key = Keys.object_version(backend.bucket, key, "null")
    generation = revision.bucket_generation
    stamp = revision.head_revision

    with :ok <- verify_generation(backend, generation),
         {:ok, %{mod_revision: ^stamp}} <- Backend.get(version_key, @linear),
         {:ok, snapshot} <- select_version(backend, key, generation, stamp, "null"),
         {:ok, result} <- read_revision(backend, snapshot, revision, limit),
         {:ok, %{mod_revision: ^stamp}} <- Backend.get(version_key, @linear),
         :ok <- verify_generation(backend, generation) do
      {:ok, result}
    else
      {:ok, _} -> {:error, :version_unavailable}
      {:error, _} = error -> unavailable_version(error)
    end
  end

  defp retained_null(result, _, _, _, _), do: result

  defp select_current(_backend, _key, _revision, _read, 0), do: {:error, :compare_retry_exhausted}

  defp select_current(backend, key, revision, read, attempts) do
    head_key = Keys.object_head(backend.bucket, key)

    with {:ok, generation} <- generation(backend),
         :ok <- expected_generation(revision, generation),
         {:ok, before} <- Backend.get(head_key, @linear),
         result <- select_head(backend, key, generation, before, revision, read),
         {:ok, after_read} <- Backend.get(head_key, @linear),
         :ok <- verify_generation(backend, generation) do
      if before == after_read do
        result
      else
        select_current(backend, key, revision, read, attempts - 1)
      end
    end
  end

  defp select_head(
         backend,
         key,
         generation,
         %{value: value, mod_revision: observed},
         revision,
         read
       ) do
    with :ok <- expected_head(revision, observed),
         {:ok, version} <- visible_version(value),
         {:ok, snapshot} <- select_version(backend, key, generation, observed, version) do
      read.(snapshot)
    end
  end

  defp select_head(_backend, _key, _generation, nil, _revision, _read), do: {:error, :not_found}

  defp visible_version(%{delete_marker: true}), do: {:error, :not_found}
  defp visible_version(%{deleted: true}), do: {:error, :not_found}

  # ESS can omit the deleted flag when a retained version becomes the head.
  defp visible_version(%{delete_marker: false, version_id: version} = head)
       when is_binary(version) do
    case Map.get(head, :deleted, false) do
      false -> {:ok, version}
      _ -> {:error, :invalid_object_metadata}
    end
  end

  defp visible_version(_), do: {:error, :invalid_object_metadata}

  defp select_version(backend, key, generation, revision, version) do
    case ObjectService.head(backend.bucket, key, version, object_opts(backend, generation)) do
      {:ok,
       %{
         delete_marker: false,
         version_id: ^version,
         metadata:
           %{
             content_hash: digest,
             size: size,
             content_type: content_type
           } = metadata
       }}
      when is_binary(digest) and is_integer(size) and size >= 0 ->
        {:ok,
         %{
           backend_id: backend.backend_id,
           bucket: backend.bucket,
           bucket_generation: generation,
           key: key,
           head_revision: revision,
           version_id: version,
           digest: digest,
           size: size,
           modified_at: metadata[:updated_at] || metadata[:created_at],
           content_type: content_type || "application/octet-stream",
           metadata: Map.get(metadata, :user_metadata, metadata[:metadata]) || %{},
           attributes: Map.take(metadata, @preserved_attributes)
         }}

      {:ok, %{delete_marker: true}} ->
        {:error, :version_unavailable}

      {:ok, _} ->
        {:error, :invalid_object_metadata}

      {:error, _} = error ->
        error
    end
  end

  defp expected_generation(nil, _generation), do: :ok
  defp expected_generation(%{bucket_generation: generation}, generation), do: :ok
  defp expected_generation(_, _generation), do: {:error, :version_unavailable}

  defp expected_head(nil, _head), do: :ok
  defp expected_head(%{head_revision: head}, head), do: :ok
  defp expected_head(_, _head), do: {:error, :version_unavailable}

  defp verify_generation(backend, expected) do
    case generation(backend) do
      {:ok, ^expected} -> :ok
      {:ok, _} -> {:error, :bucket_generation_changed}
      {:error, :bucket_not_found} -> {:error, :bucket_generation_changed}
      {:error, _} = error -> error
    end
  end

  defp read_revision(_backend, %{digest: digest} = snapshot, %{digest: digest}, :metadata_only),
    do: {:ok, snapshot}

  defp read_revision(backend, %{digest: digest} = snapshot, %{digest: digest}, max_bytes),
    do: read_bytes(backend, snapshot, max_bytes)

  defp read_revision(_backend, _snapshot, _revision, _max_bytes),
    do: {:error, :version_unavailable}

  defp read_bytes(_backend, %{size: size}, max_bytes)
       when is_integer(max_bytes) and size > max_bytes,
       do: {:error, :limit_exceeded}

  defp read_bytes(backend, snapshot, _max_bytes) do
    with {:ok, source} <- open_source(backend, snapshot),
         {:ok, bytes} <- collect_source(source, snapshot.size),
         :ok <- verify_digest(bytes, snapshot.digest) do
      {:ok, Map.put(snapshot, :bytes, bytes)}
    end
  end

  @doc "Opens the content-addressed bytes selected by an exact ESS head."
  def open_source(
        %__MODULE__{backend_id: id, bucket: bucket} = backend,
        %{backend_id: id, bucket: bucket} = snapshot,
        range \\ nil
      ) do
    metadata = %{content_hash: snapshot.digest, size: snapshot.size}
    opts = Keyword.put(object_opts(backend, snapshot.bucket_generation), :bucket, bucket)

    with :ok <- verify_generation(backend, snapshot.bucket_generation) do
      ObjectService.open_source(metadata, Keyword.put(opts, :range, range))
    end
  end

  def reduce_source(source, initial, reducer), do: Source.reduce(source, initial, reducer)

  @doc "Stages a bounded reader and publishes it only at an absent key in the pinned generation."
  def create_from_reader(backend, generation, key, file, reader, state) do
    opts =
      backend
      |> object_opts(generation)
      |> Keyword.put(:attributes, file.attributes)
      |> Keyword.update!(:metadata_opts, &Keyword.put(&1, :if_none_match, "*"))

    case ObjectService.put_from_reader(
           backend.bucket,
           key,
           reader,
           state,
           file.content_type,
           file.metadata,
           opts
         ) do
      {:ok, _, _} -> :ok
      {:error, reason, _} -> mutation_result({:error, reason})
    end
  end

  defp collect_source(source, expected_size) do
    case Source.reduce(source, {[], 0}, fn chunk, {chunks, size} ->
           next_size = size + byte_size(chunk)

           if next_size <= expected_size,
             do: {:cont, {[chunk | chunks], next_size}},
             else: {:halt, :invalid_source_size, nil}
         end) do
      {:ok, {chunks, ^expected_size}} -> {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
      {:ok, _} -> {:error, :invalid_source_size}
      {:error, {:file_open, :enoent}, _} -> {:error, :blob_not_found}
      {:error, reason, _} -> {:error, reason}
    end
  end

  defp verify_digest(bytes, expected) do
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    if digest == expected, do: :ok, else: {:error, :invalid_source_digest}
  end

  defp unavailable_version({:error, reason})
       when reason in [
              :not_found,
              :bucket_generation_changed,
              :bucket_not_found,
              :version_not_found,
              :object_not_found,
              :blob_not_found
            ],
       do: {:error, :version_unavailable}

  defp unavailable_version(result), do: result

  defp prepare(target, bytes, operation_id, condition) do
    Map.merge(target, %{
      bytes: bytes,
      condition: condition,
      operation_id: operation_id,
      candidate_version_id: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false),
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601()
    })
  end

  defp submit(backend, operation) do
    opts = object_opts(backend, operation.bucket_generation)

    opts =
      opts
      |> Keyword.put(:timestamp, operation.timestamp)
      |> Keyword.put(:attributes, operation.attributes)
      |> Keyword.update!(:metadata_opts, fn metadata_opts ->
        metadata_opts ++
          [
            operation_id: operation.operation_id,
            version_id: operation.candidate_version_id,
            timestamp: operation.timestamp
          ] ++
          condition_options(operation.condition)
      end)

    case submit_operation(backend, operation, opts) do
      {:ok, _} ->
        resolve_operation(backend, operation.operation_id)

      {:error, reason}
      when reason in [:bucket_generation_changed, :bucket_not_found, :precondition_failed] ->
        # An identical retry can fail an early bucket check before ESS reaches
        # idempotency lookup. The caller owns and persists the frozen operation.
        resolve_or_conflict(backend, operation.operation_id)

      {:error, reason} when reason in [:operation_intent_conflict, :operation_id_conflict] ->
        {:error, :operation_id_conflict}

      {:error, reason} when reason in @uncertain_reasons ->
        resolve_operation(backend, operation.operation_id)

      {:error, _} = error ->
        error
    end
  end

  defp submit_operation(backend, %{kind: :delete} = operation, opts) do
    ObjectService.delete(backend.bucket, operation.key, nil, opts)
  end

  defp submit_operation(backend, %{kind: :publish} = operation, opts) do
    attributes =
      Map.merge(operation.attributes, %{
        content_type: operation.content_type,
        metadata: operation.metadata,
        user_metadata: operation.metadata
      })

    ObjectService.commit_existing_blob(
      backend.bucket,
      operation.key,
      operation.source,
      attributes,
      opts
    )
  end

  defp submit_operation(backend, operation, opts) do
    ObjectService.put(
      backend.bucket,
      operation.key,
      operation.bytes,
      operation.content_type,
      operation.metadata,
      opts
    )
  end

  defp resolve_or_conflict(backend, operation_id) do
    case resolve_operation(backend, operation_id) do
      {:error, :operation_pending} -> {:error, :revision_conflict}
      result -> result
    end
  end

  defp condition_options(:create), do: [if_none_match: "*"]
  defp condition_options({:replace, revision}), do: [if_head_revision: revision]

  defp mutation_result({:ok, _}), do: :ok

  defp mutation_result({:error, reason})
       when reason in [:bucket_not_found, :bucket_generation_changed, :precondition_failed],
       do: {:error, :revision_conflict}

  defp mutation_result(error), do: error

  defp object_opts(backend, generation),
    do: [
      context: backend.context,
      metadata_opts: [backend: Backend, bucket_generation: generation] ++ @linear
    ]
end
