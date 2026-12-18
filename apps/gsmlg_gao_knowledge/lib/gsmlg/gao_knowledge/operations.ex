defmodule GSMLG.GaoKnowledge.Operations do
  @moduledoc "PostgreSQL intents and receipts for operations committed by ESS."

  import Ecto.Query

  alias GSMLG.GaoKnowledge.{Bundle, ExternalIndex, Okf, Projections, Text, Token}
  alias GSMLG.GaoKnowledge.State.Operation
  alias GSMLG.Repo
  alias GSMLG.Storage.EmbeddedESS

  @max_size 4_194_304

  def edit(bundle, key, actor, %{
        "request_id" => id,
        "expected_revision" => token,
        "edits" => edits
      })
      when is_binary(id) and byte_size(id) in 1..256 and is_binary(token) and
             byte_size(token) <= 8_192 and is_list(edits) and length(edits) in 1..100 do
    with true <- String.valid?(id) and not String.contains?(id, <<0>>),
         {:ok, edits} <- validate_fingerprint_edits(edits) do
      execute(bundle, key, actor, id, token, edits)
    else
      false -> {:error, :invalid_input}
      error -> error
    end
  end

  def edit(_bundle, _key, _actor, _params), do: {:error, :invalid_input}

  def replace_document(bundle, key, actor, token, text)
      when is_binary(token) and byte_size(token) <= 8_192 and is_binary(text) and
             byte_size(text) <= @max_size do
    id = Bundle.identity({:document, bundle.id, key, token, text})
    execute(bundle, key, actor, id, token, {:document, text})
  end

  def replace_document(_, _, _, _, _), do: {:error, :limit_exceeded}

  defp execute(bundle, key, actor, id, token, change) do
    params = %{bundle: bundle.id, actor: actor, request_id: id, object_key: key}
    fingerprint = Bundle.identity({key, token, change})
    prepare = fn -> prepare(bundle, params, fingerprint, token, change) end

    with {:ok, operation} <- find_or_prepare(params, fingerprint, prepare),
         {:ok, result} <- process(bundle, operation.id) do
      present(bundle, key, result)
    end
  end

  def process(bundle, id) do
    Repo.transaction(
      fn ->
        operation =
          Repo.one!(
            from(op in Operation,
              where: op.id == ^id and op.bundle == ^bundle.id,
              lock: "FOR UPDATE"
            )
          )

        complete(bundle, operation)
      end,
      timeout: 60_000
    )
  end

  def pending(bundle, limit) do
    Repo.all(
      from(op in Operation,
        where: op.bundle == ^bundle and is_nil(op.result),
        order_by: [asc: op.updated_at, asc: op.id],
        limit: ^limit,
        select: op.id
      )
    )
  end

  defp validate_fingerprint_edits(edits) do
    Enum.reduce_while(edits, {:ok, 262_144, []}, fn
      %{"old_text" => old, "new_text" => new} = edit, {:ok, remaining, acc}
      when is_binary(old) and is_binary(new) and map_size(edit) == 2 ->
        remaining = remaining - byte_size(old) - byte_size(new)

        if remaining >= 0,
          do: {:cont, {:ok, remaining, [edit | acc]}},
          else: {:halt, {:error, :limit_exceeded}}

      _, _ ->
        {:halt, {:error, :invalid_edit}}
    end)
    |> case do
      {:ok, _, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  @doc false
  def find_or_prepare(params, fingerprint, prepare) do
    identity = Map.take(params, [:bundle, :actor, :request_id])

    case Repo.get_by(Operation, identity) do
      nil ->
        case prepare.() do
          {:error, _} = error ->
            case Repo.get_by(Operation, identity) do
              nil -> error
              operation -> match_fingerprint(operation, fingerprint)
            end

          result ->
            result
        end

      operation ->
        match_fingerprint(operation, fingerprint)
    end
  end

  defp update_text(bytes, {:document, text}), do: Text.replace_document(bytes, text)
  defp update_text(bytes, edits), do: Text.edit(bytes, edits)

  defp prepare(bundle, params, fingerprint, token, change) do
    with {:ok, {bundle_id, revision}} <- Token.verify(:revision, token),
         true <- bundle_id == bundle.id and revision.key == params.object_key,
         {:ok, source} <- EmbeddedESS.read(bundle.backend, params.object_key, nil, @max_size),
         true <- Bundle.revision(source) == revision,
         {:ok, updated} <- update_text(source.bytes, change) do
      id = Ecto.UUID.generate()
      {:ok, path} = Bundle.relative_path(bundle, params.object_key)
      {diagnostics, truncated} = Okf.bounded_diagnostics(Okf.parse(path, updated).diagnostics)

      details = %{
        "before_bytes" => byte_size(source.bytes),
        "after_bytes" => byte_size(updated),
        "replacement_count" => if(is_list(change), do: length(change), else: 1),
        "diagnostics" => diagnostics,
        "diagnostics_truncated" => truncated
      }

      intent =
        if updated == source.bytes do
          {:noop, revision, details}
        else
          {:write, revision, EmbeddedESS.prepare_replace(source, updated, id), details}
        end

      persist_intent(params, id, fingerprint, intent)
    else
      false -> {:error, :revision_conflict}
      {:error, :invalid_token} -> {:error, :revision_conflict}
      {:error, _} = error -> error
    end
  end

  @doc false
  def persist_intent(params, id, fingerprint, intent) do
    now = DateTime.utc_now()

    data =
      Map.merge(params, %{
        id: id,
        fingerprint: fingerprint,
        intent: :erlang.term_to_binary(intent),
        inserted_at: now,
        updated_at: now
      })

    Repo.insert_all(Operation, [data],
      on_conflict: :nothing,
      conflict_target: [:bundle, :actor, :request_id]
    )

    Operation
    |> Repo.get_by!(Map.take(params, [:bundle, :actor, :request_id]))
    |> match_fingerprint(fingerprint)
  end

  defp match_fingerprint(%{fingerprint: fingerprint} = operation, fingerprint),
    do: {:ok, operation}

  defp match_fingerprint(_operation, _fingerprint), do: {:error, :idempotency_conflict}

  defp complete(_bundle, %{result: result}) when is_map(result), do: result

  defp complete(bundle, operation) do
    case settle(bundle, operation, :erlang.binary_to_term(operation.intent, [:safe])) do
      {:ok, result} ->
        operation
        |> Ecto.Changeset.change(result: result, intent: nil, refresh: result["changed"] == true)
        |> Repo.update!()

        result

      :pending ->
        operation
        |> Ecto.Changeset.change(updated_at: DateTime.utc_now())
        |> Repo.update!()

        %{"error" => "operation_pending", "operation_id" => operation.id}
    end
  end

  defp settle(bundle, operation, {:sync, intent}) do
    GSMLG.GaoKnowledge.Sync.Commit.settle(bundle, operation, intent)
  end

  defp settle(bundle, operation, {:noop, revision, details}) do
    case EmbeddedESS.head(bundle.backend, operation.object_key) do
      {:ok, snapshot} ->
        if Bundle.revision(snapshot) == revision do
          receipt(
            operation,
            revision,
            revision.head_revision,
            revision.version_id,
            false,
            details
          )
        else
          {:ok, %{"error" => "revision_conflict"}}
        end

      {:error, reason} when reason in [:not_found, :bucket_not_found] ->
        {:ok, %{"error" => "revision_conflict"}}

      {:error, _} ->
        :pending
    end
  end

  defp settle(bundle, operation, {:write, revision, write, details}) do
    with {:ok, result} <- recover_or_commit(bundle, operation.id, revision, write) do
      receipt(operation, revision, result.head_revision, result.version_id, true, details)
    else
      {:error, :revision_conflict} -> {:ok, %{"error" => "revision_conflict"}}
      {:error, _} -> :pending
    end
  end

  defp recover_or_commit(bundle, operation_id, revision, write) do
    if revision.backend_id == bundle.backend.backend_id do
      resolve_or_replay(bundle.backend, write, operation_id)
    else
      {:error, :operation_pending}
    end
  end

  defp resolve_or_replay(backend, write, id) do
    case EmbeddedESS.resolve_operation(backend, id) do
      {:error, :operation_pending} -> EmbeddedESS.commit(backend, write)
      receipt -> receipt
    end
  end

  defp receipt(operation, revision, head_revision, version_id, changed, details) do
    {:ok,
     %{
       "committed" => true,
       "changed" => changed,
       "operation_id" => operation.id,
       "version_id" => version_id,
       "head_revision" => head_revision,
       "summary" => details,
       "source" => Bundle.identity({revision.backend_id, revision.bucket_generation})
     }}
  end

  defp present(_bundle, _key, %{"error" => "operation_pending", "operation_id" => id}),
    do: {:error, {:operation_pending, id}}

  defp present(_bundle, _key, %{"error" => "revision_conflict"}), do: {:error, :revision_conflict}

  defp present(bundle, key, result) do
    token = current_result_revision(bundle, key, result)
    {:ok, path} = Bundle.relative_path(bundle, key)
    {local, indexed_revision, semantic} = index_state(bundle.id, path, token)

    {:ok,
     result
     |> Map.drop(~w(source head_revision))
     |> Map.put("revision", token)
     |> Map.put("fresh_read_required", is_nil(token))
     |> Map.put("index_state", local)
     |> Map.put("indexed_revision", indexed_revision)
     |> Map.put("semantic_index", semantic)}
  end

  defp index_state(_bundle_id, _path, nil), do: {"unavailable", nil, %{status: "unavailable"}}

  defp index_state(bundle_id, path, token) do
    {:ok, {^bundle_id, revision}} = Token.verify(:revision, token)
    expected = Bundle.identity(revision)

    case Projections.file(bundle_id, path) do
      %{revision: ^expected, body: body, kind: kind} = file
      when is_binary(body) and kind in ["concept", "markdown"] ->
        {"ready", token, ExternalIndex.status(file)}

      %{revision: ^expected} ->
        {"unavailable", nil, %{status: "unavailable"}}

      _ ->
        {"queued", nil, ExternalIndex.status(nil)}
    end
  end

  defp current_result_revision(bundle, key, result) do
    with {:ok, head} <- EmbeddedESS.head(bundle.backend, key),
         true <-
           head.head_revision == result["head_revision"] and
             head.version_id == result["version_id"],
         true <- Bundle.identity({head.backend_id, head.bucket_generation}) == result["source"],
         {:ok, token} <- Token.sign(:revision, {bundle.id, Bundle.revision(head)}) do
      token
    else
      _ -> nil
    end
  end
end
