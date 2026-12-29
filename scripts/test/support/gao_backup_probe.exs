defmodule GSMLG.GaoKnowledge.BackupProbe do
  @moduledoc """
  Optional tracing for the serial ESS flow tests. Never log the URL, request
  headers, response text, object contents, credentials or a full SDK error.
  """
  @behaviour ExStorageServiceSdk.Transport

  alias ExStorageServiceSdk, as: S3
  alias ExStorageServiceSdk.Transport.HTTPFetch

  def rounds do
    case Integer.parse(System.get_env("GAO_BACKUP_ROUNDS", "1")) do
      {rounds, ""} when rounds in 1..100 -> rounds
      _ -> raise ArgumentError, "GAO_BACKUP_ROUNDS must be 1..100"
    end
  end

  def start do
    id = System.unique_integer([:positive, :monotonic])
    Process.put(__MODULE__, id)

    events = [
      [:gaoxy, :admission_rejected],
      [:gaoxy, :resource_budget_rejected],
      [:gsmlg, :gao_knowledge, :backup_request_error]
    ]

    :ok = :telemetry.attach_many({__MODULE__, id}, events, &__MODULE__.event/4, id)
    stage(:setup)
    {__MODULE__, id}
  end

  def transport, do: if(Process.get(__MODULE__), do: __MODULE__, else: HTTPFetch)

  def stage(next) do
    if id = Process.get(__MODULE__) do
      now = System.monotonic_time(:millisecond)

      case Process.put(:backup_stage, {next, now}) do
        nil ->
          :ok

        {name, started} ->
          log(id, %{stage: name, elapsed_ms: now - started})
      end
    end
  end

  # Each bucket is a fresh UUID in a disposable ESS. On lost acknowledgement,
  # confirm existence first. Only retry creation after a definitive 404.
  def create_bucket(client, bucket, retries \\ 2) do
    input = %{"Bucket" => bucket}

    case S3.call(client, "CreateBucket", input, max_attempts: 1) do
      {:error, error} = result
      when retries > 0 and
             (error.http_status == 503 or error.code == :outcome_indeterminate) ->
        Process.sleep(100)

        case S3.call(client, "HeadBucket", input, overall_timeout: 5_000) do
          {:ok, _} = success -> success
          {:error, %{http_status: 404}} -> create_bucket(client, bucket, retries - 1)
          _ -> result
        end

      result ->
        result
    end
  end

  # Only for a fresh fixture key. ESS may reject a body read with 503 under
  # load. Check the object before another conditional create. The assertions
  # after restore also validate the original headers, tags and metadata.
  def seed_object(client, bucket, key, data, attrs, retries \\ 2) do
    attrs = Map.put(attrs, "IfNoneMatch", "*")

    case S3.put_object(client, bucket, key, data, attrs, max_attempts: 1, overall_timeout: 12_000) do
      {:error, error} = result
      when error.http_status in [412, 503] or error.code == :outcome_indeterminate or
             (error.category == :transport and error.code in [:einval, :econnreset, :epipe]) ->
        case S3.get_object(client, bucket, key, %{},
               max_body_bytes: byte_size(data),
               overall_timeout: 5_000
             ) do
          {:ok, %{body: ^data}} ->
            {:ok, :confirmed}

          {:error, %{http_status: 404}} when retries > 0 and error.http_status != 412 ->
            Process.sleep(200)
            seed_object(client, bucket, key, data, attrs, retries - 1)

          _ ->
            result
        end

      result ->
        result
    end
  end

  @impl true
  def request(url, request, opts) do
    started = System.monotonic_time(:millisecond)
    result = HTTPFetch.request(url, request, opts)
    {stage, _} = Process.get(:backup_stage, {:other, nil})

    measurements = %{
      stage: stage,
      operation: request.operation,
      attempt: opts[:attempt],
      bytes: opts[:content_length] || 0,
      response_ms: System.monotonic_time(:millisecond) - started
    }

    case result do
      {:ok, response} ->
        log(Process.get(__MODULE__), Map.put(measurements, :status, response.status))

      {:error, error} ->
        log(Process.get(__MODULE__), Map.put(measurements, :category, error.category))
    end

    result
  end

  @impl true
  def consume(response, acc, reducer, opts) do
    started = System.monotonic_time(:millisecond)
    result = HTTPFetch.consume(response, acc, reducer, opts)
    {stage, _} = Process.get(:backup_stage, {:other, nil})

    case result do
      {:ok, _, %{bytes: bytes}} when bytes > 0 ->
        log(Process.get(__MODULE__), %{
          stage: stage,
          received: bytes,
          body_ms: System.monotonic_time(:millisecond) - started
        })

      _ ->
        :ok
    end

    result
  end

  @impl true
  defdelegate close(response), to: HTTPFetch

  def event([:gaoxy, event], _, %{reason: reason}, id) when is_atom(reason),
    do: log(id, %{event: event, reason: reason})

  def event([:gsmlg, :gao_knowledge, :backup_request_error], %{attempt: n}, metadata, id),
    do: log(id, Map.put(Map.take(metadata, [:operation, :category, :status, :code]), :attempt, n))

  def event(_, _, _, _), do: :ok

  defp log(id, values), do: IO.puts(:stderr, Jason.encode!(Map.put(values, :run, id)))
end
