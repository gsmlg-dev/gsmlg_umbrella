defmodule GSMLG.GaoKnowledge.Sync.Commit do
  @moduledoc """
  Guarded publication from an operation-specific hidden S3 object. The durable
  intent binds the immutable CAS blob, never a mutable staging key.
  """

  import Ecto.Query

  alias GSMLG.GaoKnowledge.{Bundle, Operations, Token}
  alias GSMLG.GaoKnowledge.State.{Operation, Scan}
  alias GSMLG.GaoKnowledge.Sync.Journal
  alias GSMLG.Repo
  alias GSMLG.Storage.EmbeddedESS

  def request(ctx, action, %{"request_id" => id} = params)
      when is_binary(id) and byte_size(id) in 1..256 do
    if String.valid?(id) and not String.contains?(id, <<0>>) do
      identity = %{actor: "sync:" <> ctx.actor, bundle: ctx.bundle.id, request_id: id}
      handle(ctx, action, params, identity)
    else
      {:error, :invalid_input}
    end
  end

  def request(_, _, _), do: {:error, :invalid_input}

  defp handle(ctx, :receipt, params, identity) when map_size(params) == 2 do
    case Repo.get_by(Operation, identity) do
      nil -> {:error, :not_found}
      op -> process(ctx, op)
    end
  end

  defp handle(ctx, :stage, params, _identity) when map_size(params) == 4 do
    with {:ok, key} <- stage_key(ctx, params) do
      {:ok, %{bucket: ctx.bundle.bucket, key: key}}
    end
  end

  defp handle(ctx, :commit, %{"path" => path} = params, identity) do
    with {:ok, key} <- Bundle.key(ctx.bundle, path) do
      attrs = Map.put(identity, :object_key, key)
      fingerprint = Bundle.identity(params)

      prepare = fn ->
        id = Ecto.UUID.generate()

        with {:ok, intent} <- prepare(ctx, key, id, params) do
          Operations.persist_intent(attrs, id, fingerprint, {:sync, intent})
        end
      end

      with {:ok, op} <- Operations.find_or_prepare(attrs, fingerprint, prepare) do
        process(ctx, op)
      end
    end
  end

  defp handle(_, _, _, _), do: {:error, :invalid_input}

  defp process(ctx, op) do
    case Operations.process(ctx.bundle, op.id) do
      {:ok, %{"source" => source} = result} when source == ctx.source ->
        {:ok, Map.drop(result, ~w(source changed))}

      {:ok, %{"error" => "operation_pending"}} ->
        {:error, :operation_pending}

      {:ok, _} ->
        {:error, :scope_changed}

      error ->
        error
    end
  end

  defp stage_key(ctx, %{"sha256" => digest, "size" => size, "request_id" => request_id})
       when is_binary(digest) and byte_size(digest) == 64 and is_integer(size) and size >= 0 do
    actor = Bundle.identity(ctx.actor)
    suffix = Bundle.identity({ctx.scope, request_id, digest, size})
    key = ".gsmlg-sync/v1/#{ctx.bundle.id}/#{actor}/#{suffix}"

    if Regex.match?(~r/\A[0-9a-f]{64}\z/, digest),
      do: {:ok, key},
      else: {:error, :invalid_input}
  end

  defp stage_key(_, _), do: {:error, :invalid_input}

  defp prepare(ctx, key, id, %{"action" => "create"} = params) when map_size(params) == 6 do
    target =
      EmbeddedESS.prepare_create(
        ctx.bundle.backend,
        ctx.generation,
        key,
        <<>>,
        MIME.from_path(params["path"]),
        id
      )

    publish(ctx, target, params)
  end

  defp prepare(ctx, key, id, %{"action" => action, "expected_revision" => token} = params)
       when (action == "replace" and map_size(params) == 7) or
              (action == "delete" and map_size(params) == 5) do
    with {:ok, {bundle, %{key: ^key} = revision}} when bundle == ctx.bundle.id <-
           Token.verify(:revision, token),
         {:ok, head} <- EmbeddedESS.head(ctx.bundle.backend, key),
         true <- Bundle.revision(head) == revision and head.bucket_generation == ctx.generation do
      case action do
        "replace" ->
          publish(ctx, EmbeddedESS.prepare_replace(head, <<>>, id), params)

        "delete" ->
          {:ok, %{write: EmbeddedESS.prepare_delete(head, id)}}
      end
    else
      {:error, reason} when reason not in [:not_found, :invalid_token] -> {:error, :unavailable}
      _ -> {:ok, %{conflict: ctx.source}}
    end
  end

  defp prepare(_, _, _, _), do: {:error, :invalid_input}

  defp publish(ctx, target, params) do
    with {:ok, key} <- stage_key(ctx, params),
         {:ok, staged} <- EmbeddedESS.head(ctx.bundle.backend, key),
         true <- staged.digest == params["sha256"] and staged.size == params["size"],
         {:ok, write} <- EmbeddedESS.prepare_publish(staged, target) do
      {:ok, %{write: write}}
    else
      false -> {:error, :staging_mismatch}
      {:error, :not_found} -> {:error, :staging_mismatch}
      {:error, _} = error -> error
    end
  end

  # Called under the durable operation's PostgreSQL row lock, also by recovery.
  def settle(bundle, op, %{conflict: source}), do: conflict(bundle, op, source)

  def settle(bundle, op, %{write: write}) do
    source = Bundle.identity({write.backend_id, write.bucket_generation})
    scan = Repo.one(from(s in Scan, where: s.bundle == ^bundle.id, lock: "FOR UPDATE"))

    case resolve(bundle.backend, write) do
      {:ok, receipt} ->
        head = committed_head(write, receipt)
        record_commit(bundle, scan, source, head)
        {:ok, receipt(op, head, source)}

      {:error, :revision_conflict} ->
        conflict(bundle, op, source)

      {:error, {:filesystem_namespace_conflicts, _}} ->
        {:ok, failure(op, source, "namespace_conflict")}

      {:error, reason}
      when reason in [:blob_not_found, :blob_size_mismatch, :checksum_mismatch] ->
        {:ok, failure(op, source, "staging_mismatch")}

      {:error, :operation_id_conflict} ->
        {:ok, failure(op, source, "idempotency_conflict")}

      {:error, _} ->
        :pending
    end
  end

  defp resolve(backend, write) do
    case EmbeddedESS.resolve_operation(backend, write.operation_id) do
      {:error, :operation_pending} -> EmbeddedESS.commit(backend, write)
      receipt -> receipt
    end
  end

  defp committed_head(write, receipt) do
    fields = Map.take(write, [:backend_id, :bucket, :bucket_generation, :key])
    head = Map.put(fields, :head_revision, receipt.head_revision)

    case write.kind do
      :delete ->
        head

      :publish ->
        Map.merge(head, %{
          version_id: receipt.version_id,
          digest: write.source.content_hash,
          size: write.source.size
        })
    end
  end

  defp record_commit(bundle, %{identity: source}, source, head) do
    # Store the exact committed revision. The durable refresh queue separately
    # reconciles the latest S3 head, which can already be different on retry.
    {:ok, path} = Bundle.relative_path(bundle, head.key)
    Journal.record(bundle.id, path, head)
  end

  defp record_commit(_, _, _, _), do: :ok

  defp receipt(op, head, source) do
    result = %{
      "source" => source,
      "changed" => true,
      "committed" => true,
      "operation_id" => Journal.operation_id(head),
      "request_id" => op.request_id
    }

    if head[:version_id] do
      {:ok, token} = Token.sign(:revision, {op.bundle, Bundle.revision(head)})
      Map.put(result, "revision", token)
    else
      Map.put(result, "deleted", true)
    end
  end

  defp conflict(bundle, op, source) do
    result = failure(op, source, "revision_conflict")

    case EmbeddedESS.head(bundle.backend, op.object_key) do
      {:ok, head} ->
        if Bundle.identity({head.backend_id, head.bucket_generation}) == source do
          {:ok, path} = Bundle.relative_path(bundle, op.object_key)
          current = Journal.file(bundle.id, path, Bundle.revision(head), head.size)
          {:ok, Map.put(result, "current", current)}
        else
          {:ok, result}
        end

      {:error, :not_found} ->
        {:ok, Map.put(result, "current", nil)}

      {:error, _} ->
        {:ok, result}
    end
  end

  defp failure(op, source, code),
    do: %{"source" => source, "error" => code, "request_id" => op.request_id}
end
