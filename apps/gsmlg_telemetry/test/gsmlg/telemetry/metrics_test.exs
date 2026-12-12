defmodule GSMLG.Telemetry.MetricsTest do
  use ExUnit.Case, async: false

  alias GSMLG.Telemetry.Metrics

  setup do
    unless Process.whereis(Metrics), do: start_supervised!(Metrics)
    Metrics.reset_metrics()
    on_exit(fn -> Metrics.reset_metrics() end)
  end

  test "keeps bounded raw history while summarizing every event" do
    query = [:metrics_test, :repo, :query]
    cache = [:metrics_test, :cache, :hit]

    for sequence <- 1..1_200 do
      status = if rem(sequence, 4) == 0, do: :error, else: :ok
      Metrics.record_event(query, %{duration: 8, value: sequence}, %{status: status})
    end

    Metrics.record_event(cache, %{duration: 4}, %{})
    summary = Metrics.get_summary()

    assert summary.total_events >= 1_201
    assert {query, 1_200} in summary.top_events

    assert {query, %{total_count: 1_200, error_count: 300, error_rate: 25.0}} in summary.error_rates

    assert {query, [duration: 8.0]} in summary.average_durations
    assert {cache, [duration: 4.0]} in summary.average_durations

    assert summary.recent_activity.count >= 1_201
    assert length(summary.recent_activity.events) == 10

    assert Enum.any?(summary.recent_activity.events, fn
             {{^cache, timestamp}, %{event_name: ^cache, timestamp: timestamp}} -> true
             _event -> false
           end)

    retained_query_events = Metrics.get_metrics(query)
    assert length(retained_query_events) < 1_000

    assert Enum.any?(retained_query_events, fn
             [
               {^query, timestamp},
               %{event_name: ^query, measurements: %{value: 1_200}, timestamp: timestamp}
             ] ->
               true

             _event ->
               false
           end)

    metrics = Metrics.get_metrics()
    assert {{:count, query}, 1_200} in metrics

    retained_raw_events = for {{_, timestamp}, event} <- metrics, is_integer(timestamp), do: event
    assert length(retained_raw_events) == 1_000

    refute Enum.any?(retained_raw_events, fn event ->
             match?(%{event_name: ^query, measurements: %{value: 1}}, event)
           end)
  end

  test "reset clears stored events and cumulative metrics" do
    event = [:metrics_test, :reset]
    Metrics.record_event(event, %{duration: 100}, %{kind: :exit})
    assert Metrics.get_metrics(event) != []

    Metrics.reset_metrics()

    assert Metrics.get_metrics(event) == []
    summary = Metrics.get_summary()
    refute List.keymember?(summary.top_events, event, 0)
    refute List.keymember?(summary.error_rates, event, 0)
    refute List.keymember?(summary.average_durations, event, 0)

    refute Enum.any?(summary.recent_activity.events, fn {{event_name, _timestamp}, _details} ->
             event_name == event
           end)
  end
end
