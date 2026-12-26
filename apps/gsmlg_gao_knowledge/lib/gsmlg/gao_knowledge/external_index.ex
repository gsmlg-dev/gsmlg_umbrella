defmodule GSMLG.GaoKnowledge.ExternalIndex do
  @moduledoc "Revision-scoped delivery and search using the existing optional index service."

  import Ecto.Query

  alias GSMLG.GaoKnowledge.{Bundle, LabelSelector}
  alias GSMLG.GaoKnowledge.ExternalIndex.Provider
  alias GSMLG.GaoKnowledge.State.{File, Index}
  alias GSMLG.Repo

  @profile "bge-m3-markdown-v1"
  @retryable ~w(queued accepted processing)

  def enqueue(%File{kind: "concept", body: body} = file, head) when is_binary(body) do
    if configured?() do
      case Repo.get(Index, file.id) do
        %{desired_revision: revision, profile: @profile} when revision == file.revision -> :ok
        _ -> desired(file, head)
      end
    else
      clear(file.id)
    end
  end

  def enqueue(file, _head), do: clear(file.id)

  def clear(file_id), do: Repo.delete_all(from(i in Index, where: i.file_id == ^file_id))

  def active_profile, do: if(configured?(), do: @profile)

  # A matching object revision alone is insufficient after enabling or
  # disabling indexing. Let enqueue/2 repair any missing or stale state.
  def with_current_index(files) do
    joined = from(f in files, left_join: i in Index, on: i.file_id == f.id)

    if configured?() do
      from([f, i] in joined,
        where:
          (f.kind == "concept" and not is_nil(f.body) and i.profile == @profile and
             i.desired_revision == f.revision) or
            ((f.kind != "concept" or is_nil(f.body)) and is_nil(i.file_id))
      )
    else
      from([_f, i] in joined, where: is_nil(i.file_id))
    end
  end

  def configured? do
    config = Provider.config()

    Bundle.settings()[:semantic_index] == true and
      present?(config[:index_url]) and present?(config[:search_url])
  end

  def deliver_batch(bundle_id) do
    with true <- configured?(),
         backend_id when is_binary(backend_id) <- Bundle.backend_identity(bundle_id) do
      now = DateTime.utc_now()

      Repo.all(
        from(i in Index,
          join: f in File,
          on: i.file_id == f.id and i.desired_revision == f.revision and not f.deleted,
          where: f.bundle == ^bundle_id and f.backend_id == ^backend_id,
          where: i.status in @retryable,
          where: i.next_attempt_at <= ^now,
          order_by: [asc: i.next_attempt_at, asc: i.file_id],
          limit: 2,
          select: {i, f}
        )
      )
      |> Enum.each(&deliver/1)
    end

    :ok
  end

  def backlog(bundle_id) do
    with true <- configured?(),
         backend_id when is_binary(backend_id) <- Bundle.backend_identity(bundle_id) do
      Repo.aggregate(
        from(i in Index,
          join: f in File,
          on: f.id == i.file_id and not f.deleted,
          where: f.bundle == ^bundle_id and f.backend_id == ^backend_id,
          where: i.status in ^(@retryable ++ ["failed"])
        ),
        :count
      )
    else
      _ -> 0
    end
  end

  def search(bundle, query, limit, label)
      when is_binary(query) and byte_size(query) in 1..1_024 and is_integer(limit) and
             limit in 1..100 and is_binary(label) do
    with true <- configured?(),
         backend_id when is_binary(backend_id) <- Bundle.backend_identity(bundle),
         {:ok, hits} <- Provider.hits(query, limit * 2, ""),
         {:ok, selectors} <- LabelSelector.parse(label) do
      paths = current_hits(bundle, backend_id, hits, selectors)
      {:ok, Enum.take(paths, limit)}
    else
      _ -> {:error, :search_unavailable}
    end
  end

  def search(_bundle, _query, _limit, _label), do: {:error, :invalid_query}

  def status(nil), do: %{status: if(configured?(), do: "queued", else: "unavailable")}

  def status(%File{kind: "concept", body: body} = file) when is_binary(body) do
    if configured?() do
      Repo.one(
        from(i in Index,
          where: i.file_id == ^file.id and i.desired_revision == ^file.revision,
          where: i.profile == @profile,
          select: map(i, [:status, :desired_revision, :indexed_revision, :error])
        )
      ) || %{status: "queued"}
    else
      %{status: "unavailable"}
    end
  end

  def status(%File{}), do: %{status: "unavailable"}

  defp desired(file, head) do
    hash =
      Bundle.hash(:erlang.term_to_binary({file.bundle, file.object_key, file.revision, @profile}))

    {:ok, external_id} = Ecto.UUID.load(binary_part(hash, 0, 16))
    now = DateTime.utc_now()
    {requested_at, status, error} = source_time(head.modified_at, now)

    Repo.insert_all(
      Index,
      [
        %{
          file_id: file.id,
          external_id: external_id,
          desired_revision: file.revision,
          indexed_revision: nil,
          status: status,
          requested_at: requested_at,
          next_attempt_at: now,
          profile: @profile,
          error: error
        }
      ],
      on_conflict: :replace_all,
      conflict_target: [:file_id]
    )
  end

  defp source_time(value, fallback) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, date, _} -> {%{date | microsecond: {elem(date.microsecond, 0), 6}}, "queued", nil}
      _ -> source_time(nil, fallback)
    end
  end

  defp source_time(nil, fallback), do: {fallback, "failed", "source_timestamp_unavailable"}

  defp deliver({index, file}) do
    now = DateTime.utc_now()
    lease_until = DateTime.add(now, 60, :second)

    {claimed, _} =
      Repo.update_all(
        from(i in Index,
          where: i.file_id == ^file.id and i.desired_revision == ^index.desired_revision,
          where: i.status in @retryable and i.next_attempt_at <= ^now
        ),
        set: [status: "processing", next_attempt_at: lease_until]
      )

    if claimed == 1, do: deliver_claimed(index, file, lease_until)
  end

  defp deliver_claimed(index, file, lease_until) do
    note = %{
      id: index.external_id,
      title: file.title || file.path,
      content: file.body,
      updated_at: index.requested_at
    }

    result = Provider.deliver_version(note, index.external_id)
    {status, indexed, error, delay} = delivery_state(result, index.desired_revision)

    Repo.update_all(
      from(i in Index,
        where: i.file_id == ^file.id and i.desired_revision == ^index.desired_revision,
        where: i.status == "processing" and i.next_attempt_at == ^lease_until
      ),
      set: [
        status: status,
        indexed_revision: indexed,
        error: error,
        next_attempt_at: later(delay)
      ]
    )
  end

  defp delivery_state({:ok, "completed"}, revision), do: {"ready", revision, nil, 0}
  defp delivery_state({:ok, "accepted"}, _revision), do: {"accepted", nil, nil, 60}
  defp delivery_state({:cancel, _}, _revision), do: {"failed", nil, "provider_rejected", 0}
  defp delivery_state({:error, _}, _revision), do: {"queued", nil, "provider_unavailable", 60}

  defp later(seconds), do: DateTime.add(DateTime.utc_now(), seconds, :second)

  defp current_hits(bundle, backend_id, hits, selectors) do
    minimum = Provider.config()[:minimum_score] || 0.01

    scored =
      for %{"id" => id, "score" => score} <- hits,
          is_binary(id) and is_number(score) and score >= minimum,
          {:ok, uuid} <- [Ecto.UUID.cast(id)],
          do: {uuid, score}

    ids = Enum.map(scored, &elem(&1, 0))

    current =
      Repo.all(
        from(i in Index,
          join: f in File,
          on: i.file_id == f.id and i.desired_revision == f.revision,
          where:
            f.bundle == ^bundle and f.backend_id == ^backend_id and not f.deleted and
              i.external_id in ^ids,
          select: {i.external_id, {f.path, f.metadata}}
        )
      )
      |> Map.new()

    for {id, score} <- scored,
        {path, metadata} <- [current[id]],
        LabelSelector.matches_all?(projected_labels(metadata), selectors),
        do: %{path: path, score: score}
  end

  @doc false
  def projected_labels(%{"x-gsmlg-labels" => labels}) when is_list(labels) do
    Enum.flat_map(labels, fn
      %{"key" => key, "value" => value} = label
      when is_binary(key) and (is_binary(value) or is_nil(value)) ->
        [%{key: key, value: value || "", value_type: label["value_type"] || "text"}]

      _ ->
        []
    end)
  end

  def projected_labels(_), do: []
  defp present?(str), do: is_binary(str) and String.trim(str) != ""
end
