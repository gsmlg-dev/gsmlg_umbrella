defmodule GSMLG.Telemetry.Metrics do
  @moduledoc """
  Metrics collection and aggregation for GSMLG applications.

  This module provides functionality to collect, store, and aggregate
  telemetry metrics across the application.
  """

  use GenServer
  require Logger
  alias Telemetry.Metrics

  @raw_history_limit 1_000
  @recent_activity_window_ms 60_000

  defp default_metrics do
    [
      # Phoenix metrics
      Metrics.distribution("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond},
        reporter_options: [buckets: [10, 25, 50, 100, 250, 500, 1000, 2500, 5000]]
      ),
      Metrics.distribution("phoenix.router_dispatch.stop.duration",
        unit: {:native, :millisecond},
        reporter_options: [buckets: [10, 25, 50, 100, 250, 500, 1000, 2500, 5000]]
      ),
      Metrics.counter("phoenix.router_dispatch.stop.count"),
      Metrics.sum("phoenix.router_dispatch.stop.duration", unit: {:native, :millisecond}),
      Metrics.last_value("phoenix.endpoint.stop.system_time"),
      Metrics.last_value("phoenix.router_dispatch.stop.system_time"),

      # LiveView metrics
      Metrics.distribution("phoenix.live_view.mount.stop.duration",
        unit: {:native, :millisecond},
        reporter_options: [buckets: [10, 25, 50, 100, 250, 500, 1000, 2500, 5000]]
      ),
      Metrics.distribution("phoenix.live_view.handle_params.stop.duration",
        unit: {:native, :millisecond},
        reporter_options: [buckets: [10, 25, 50, 100, 250, 500, 1000, 2500, 5000]]
      ),
      Metrics.counter("phoenix.live_view.mount.stop.count"),
      Metrics.counter("phoenix.live_view.handle_params.stop.count"),

      # Database metrics
      Metrics.distribution("ecto.repo.query.total_time",
        unit: {:native, :millisecond},
        reporter_options: [buckets: [1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000]]
      ),
      Metrics.distribution("ecto.repo.query.decode_time",
        unit: {:native, :millisecond},
        reporter_options: [buckets: [1, 5, 10, 25, 50, 100, 250, 500, 1000]]
      ),
      Metrics.distribution("ecto.repo.query.query_time",
        unit: {:native, :millisecond},
        reporter_options: [buckets: [1, 5, 10, 25, 50, 100, 250, 500, 1000]]
      ),
      Metrics.distribution("ecto.repo.query.queue_time",
        unit: {:native, :millisecond},
        reporter_options: [buckets: [1, 5, 10, 25, 50, 100, 250, 500, 1000]]
      ),
      Metrics.counter("ecto.repo.query.count"),
      Metrics.sum("ecto.repo.query.total_time", unit: {:native, :millisecond}),

      # VM metrics
      Metrics.last_value("vm.memory.total", unit: :byte),
      Metrics.last_value("vm.memory.processes", unit: :byte),
      Metrics.last_value("vm.memory.processes_used", unit: :byte),
      Metrics.last_value("vm.memory.system", unit: :byte),
      Metrics.last_value("vm.memory.atom", unit: :byte),
      Metrics.last_value("vm.memory.atom_used", unit: :byte),
      Metrics.last_value("vm.memory.binary", unit: :byte),
      Metrics.last_value("vm.memory.code", unit: :byte),
      Metrics.last_value("vm.memory.ets", unit: :byte),
      Metrics.last_value("vm.total_run_queue_lengths.total"),
      Metrics.last_value("vm.total_run_queue_lengths.cpu"),
      Metrics.last_value("vm.total_run_queue_lengths.io"),
      Metrics.last_value("vm.system_counts.process_count"),
      Metrics.last_value("vm.system_counts.atom_count"),
      Metrics.last_value("vm.system_counts.port_count"),

      # Application-specific metrics
      Metrics.distribution("gsmlg.web.request.duration",
        unit: {:native, :millisecond},
        reporter_options: [buckets: [10, 25, 50, 100, 250, 500, 1000, 2500, 5000]]
      ),
      Metrics.counter("gsmlg.web.request.count"),
      Metrics.counter("gsmlg.web.request.error_count"),
      Metrics.last_value("gsmlg.web.request.status"),
      Metrics.distribution("gsmlg.repo.query.duration",
        unit: {:native, :millisecond},
        reporter_options: [buckets: [1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000]]
      ),
      Metrics.counter("gsmlg.repo.query.count"),
      Metrics.counter("gsmlg.repo.query.error_count"),
      Metrics.sum("gsmlg.repo.query.duration", unit: {:native, :millisecond}),

      # Custom business metrics
      Metrics.counter("gsmlg.user.login.count"),
      Metrics.counter("gsmlg.user.logout.count"),
      Metrics.counter("gsmlg.user.register.count"),
      Metrics.distribution("gsmlg.cache.hit.duration", unit: {:native, :millisecond}),
      Metrics.counter("gsmlg.cache.hit.count"),
      Metrics.counter("gsmlg.cache.miss.count"),
      Metrics.distribution("gsmlg.external_api.request.duration", unit: {:native, :millisecond}),
      Metrics.counter("gsmlg.external_api.request.count"),
      Metrics.counter("gsmlg.external_api.error.count")
    ]
  end

  defstruct [
    :metrics,
    :ets_table,
    history: :queue.new(),
    history_size: 0,
    activity: :queue.new(),
    activity_count: 0
  ]

  @doc """
  Start the metrics collector.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    config = Application.get_all_env(:gsmlg_telemetry) |> Keyword.merge(opts)
    GenServer.start_link(__MODULE__, config, name: __MODULE__)
  end

  @doc """
  Record a telemetry event.
  """
  @spec record_event([atom()], map(), map()) :: :ok
  def record_event(event_name, measurements, metadata) do
    GenServer.cast(__MODULE__, {:record_event, event_name, measurements, metadata})
  end

  @doc """
  Get cumulative metric values and up to the 1,000 most recent raw events.
  """
  @spec get_metrics() :: [{tuple(), term()}]
  def get_metrics do
    GenServer.call(__MODULE__, :get_metrics)
  end

  @doc """
  Get retained raw events for a specific event name.
  """
  @spec get_metrics([atom()]) :: [[{[atom()], integer()} | map()]]
  def get_metrics(event_name) do
    GenServer.call(__MODULE__, {:get_metrics, event_name})
  end

  @doc """
  Reset all metrics.
  """
  @spec reset_metrics() :: :ok
  def reset_metrics do
    GenServer.cast(__MODULE__, :reset_metrics)
  end

  @doc """
  Get metrics summary (aggregated values).
  """
  @spec get_summary() :: map()
  def get_summary do
    GenServer.call(__MODULE__, :get_summary)
  end

  @impl true
  def init(config) do
    # Create ETS table for storing metrics
    ets_table =
      :ets.new(:gsmlg_telemetry_metrics, [
        :set,
        :public,
        :named_table,
        {:read_concurrency, true},
        {:write_concurrency, true}
      ])

    # Initialize metrics
    metrics = initialize_metrics(config)

    {:ok, %__MODULE__{metrics: metrics, ets_table: ets_table}}
  end

  @impl true
  def handle_cast({:record_event, event_name, measurements, metadata}, state) do
    timestamp = System.system_time(:millisecond)
    recorded_at = System.monotonic_time(:millisecond)

    event = %{
      event_name: event_name,
      measurements: measurements,
      metadata: metadata,
      timestamp: timestamp
    }

    update_aggregated_metrics(state.ets_table, event)

    state =
      state
      |> store_raw_event(recorded_at, {{event_name, timestamp}, event})
      |> record_activity(recorded_at)

    {:noreply, state}
  end

  @impl true
  def handle_cast(:reset_metrics, state) do
    :ets.delete_all_objects(state.ets_table)

    {:noreply,
     %{state | history: :queue.new(), history_size: 0, activity: :queue.new(), activity_count: 0}}
  end

  @impl true
  def handle_call(:get_metrics, _from, state) do
    raw_events = Enum.map(:queue.to_list(state.history), fn {_recorded_at, event} -> event end)
    metrics = :ets.tab2list(state.ets_table) ++ raw_events
    {:reply, metrics, state}
  end

  @impl true
  def handle_call({:get_metrics, event_name}, _from, state) do
    metrics =
      for {_recorded_at, {{^event_name, _timestamp} = key, event}} <-
            :queue.to_list(state.history),
          do: [key, event]

    {:reply, metrics, state}
  end

  @impl true
  def handle_call(:get_summary, _from, state) do
    cutoff = System.monotonic_time(:millisecond) - @recent_activity_window_ms
    state = prune_activity(state, cutoff)
    summary = calculate_summary(state, cutoff)
    {:reply, summary, state}
  end

  @impl true
  def handle_call(:get_configured_metrics, _from, state) do
    {:reply, state.metrics, state}
  end

  defp initialize_metrics(config) do
    custom_metrics = Keyword.get(config, :metrics, default_metrics())

    Enum.map(custom_metrics, fn metric ->
      case metric do
        name when is_atom(name) or is_list(name) ->
          create_metric_from_name(name)

        %{__struct__: Telemetry.Metrics.Counter} = metric ->
          metric

        %{__struct__: Telemetry.Metrics.Distribution} = metric ->
          metric

        %{__struct__: Telemetry.Metrics.LastValue} = metric ->
          metric

        %{__struct__: Telemetry.Metrics.Sum} = metric ->
          metric

        %{__struct__: Telemetry.Metrics.Summary} = metric ->
          metric

        _ ->
          Logger.warning("Invalid metric definition: #{inspect(metric)}")
          nil
      end
    end)
    |> Enum.filter(& &1)
  end

  defp create_metric_from_name(name) do
    # Try to infer metric type from name
    last_name = List.last(name)
    last_name_str = Atom.to_string(last_name)

    cond do
      String.contains?(last_name_str, "duration") ->
        distribution(name, unit: {:native, :millisecond})

      String.contains?(last_name_str, "count") ->
        counter(name)

      String.contains?(last_name_str, "total") ->
        sum(name)

      true ->
        last_value(name)
    end
  end

  defp store_raw_event(%{history_size: @raw_history_limit} = state, recorded_at, event) do
    history = :queue.in({recorded_at, event}, :queue.drop(state.history))
    %{state | history: history}
  end

  defp store_raw_event(state, recorded_at, event) do
    history = :queue.in({recorded_at, event}, state.history)
    %{state | history: history, history_size: state.history_size + 1}
  end

  defp record_activity(state, recorded_at) do
    state = prune_activity(state, recorded_at - @recent_activity_window_ms)

    # Count every event, coalescing timestamps independently of raw event retention.
    activity =
      case :queue.peek_r(state.activity) do
        {:value, {^recorded_at, count}} ->
          :queue.in({recorded_at, count + 1}, :queue.drop_r(state.activity))

        _other ->
          :queue.in({recorded_at, 1}, state.activity)
      end

    %{state | activity: activity, activity_count: state.activity_count + 1}
  end

  defp prune_activity(state, cutoff) do
    case :queue.peek(state.activity) do
      {:value, {recorded_at, count}} when recorded_at < cutoff ->
        activity = :queue.drop(state.activity)

        prune_activity(
          %{state | activity: activity, activity_count: state.activity_count - count},
          cutoff
        )

      _other ->
        state
    end
  end

  defp update_aggregated_metrics(table, %{
         event_name: event_name,
         measurements: measurements,
         metadata: metadata,
         timestamp: timestamp
       }) do
    # Count events
    count_key = {:count, event_name}
    :ets.update_counter(table, count_key, 1, {count_key, 0})

    # Sum duration measurements
    Enum.each(measurements, fn
      {key, value} when is_number(value) ->
        if String.contains?(Atom.to_string(key), "duration") or
             String.contains?(Atom.to_string(key), "time") do
          sum_key = {:sum, event_name, key}
          current_sum = :ets.lookup_element(table, sum_key, 2, 0)
          :ets.insert(table, {sum_key, current_sum + value})
        end

      _ ->
        :ok
    end)

    # Track last values
    Enum.each(measurements, fn {key, value} ->
      last_key = {:last, event_name, key}

      :ets.insert(table, {last_key, %{value: value, timestamp: timestamp}})
    end)

    # Track error counts
    if metadata[:status] == :error or metadata[:kind] do
      error_key = {:error_count, event_name}
      :ets.update_counter(table, error_key, 1, {error_key, 0})
    end
  end

  defp calculate_summary(state, cutoff) do
    {counts, errors, duration_sums} =
      :ets.foldl(
        fn
          {{:count, event_name}, count}, {counts, errors, sums} ->
            {Map.put(counts, event_name, count), errors, sums}

          {{:error_count, event_name}, count}, {counts, errors, sums} ->
            {counts, Map.put(errors, event_name, count), sums}

          {{:sum, event_name, measurement}, sum}, {counts, errors, sums} ->
            sums = Map.update(sums, event_name, [{measurement, sum}], &[{measurement, sum} | &1])
            {counts, errors, sums}

          {{:last, _event_name, _measurement}, _value}, summary ->
            summary
        end,
        {%{}, %{}, %{}},
        state.ets_table
      )

    error_rates =
      for {event_name, total_count} <- counts do
        error_count = Map.get(errors, event_name, 0)
        rate = error_count / total_count * 100
        {event_name, %{total_count: total_count, error_count: error_count, error_rate: rate}}
      end

    average_durations =
      for {event_name, measurements} <- duration_sums do
        count = Map.fetch!(counts, event_name)
        averages = Enum.map(measurements, fn {measurement, sum} -> {measurement, sum / count} end)
        {event_name, averages}
      end

    recent_events =
      state.history
      |> :queue.to_list()
      |> Enum.take(-10)
      |> Enum.flat_map(fn
        {recorded_at, event} when recorded_at >= cutoff -> [event]
        _older_event -> []
      end)

    %{
      total_events: counts |> Map.values() |> Enum.sum(),
      top_events: counts |> Enum.sort_by(&elem(&1, 1), :desc) |> Enum.take(10),
      error_rates: Enum.sort_by(error_rates, fn {_event, rates} -> rates.error_rate end, :desc),
      average_durations: average_durations,
      recent_activity: %{count: state.activity_count, events: recent_events}
    }
  end

  # Helper functions to create metrics

  defp counter(name), do: Telemetry.Metrics.counter(name)

  defp sum(name, opts \\ []), do: Telemetry.Metrics.sum(name, opts)

  defp last_value(name, opts \\ []), do: Telemetry.Metrics.last_value(name, opts)

  defp distribution(name, opts), do: Telemetry.Metrics.distribution(name, opts)

  @doc """
  Get the configured metrics list.
  """
  @spec get_configured_metrics() :: [Telemetry.Metrics.t()]
  def get_configured_metrics do
    GenServer.call(__MODULE__, :get_configured_metrics)
  end
end
