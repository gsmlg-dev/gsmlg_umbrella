defmodule GSMLG.GaoKnowledge.Backup.Job do
  @moduledoc """
  Coordinates one interactive backup or verification per bundle. Browser
  connections only observe progress. The authoritative result is on S3.
  """
  use GenServer

  alias GSMLG.GaoKnowledge.{Backup, Bundle}

  @topic "gao_knowledge:backups"
  @idle %{state: :idle, report: nil}

  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  def subscribe, do: Phoenix.PubSub.subscribe(GSMLG.PubSub, @topic)
  def status(bundle), do: GenServer.call(__MODULE__, {:status, bundle})
  def run(bundle, action), do: GenServer.call(__MODULE__, {:run, bundle, action})

  @impl true
  def init(_), do: {:ok, %{tasks: %{}, jobs: %{}}}

  @impl true
  def handle_call({:status, bundle}, _from, state),
    do: {:reply, Map.get(state.jobs, bundle, @idle), state}

  def handle_call({:run, bundle, action}, _from, state) do
    current = Map.get(state.jobs, bundle, @idle)

    cond do
      current.state == :running ->
        {:reply, {:error, :already_running}, state}

      is_nil(Bundle.backend_identity(bundle)) ->
        {:reply, {:error, :forbidden}, state}

      action == :export or (action == :verify and current.report != nil) ->
        task =
          Task.Supervisor.async_nolink(GSMLG.TaskSupervisor, fn ->
            perform(bundle, action, current.report)
          end)

        job = %{state: :running, action: action, report: current.report, done: 0, total: nil}
        state = put_in(state.tasks[task.ref], bundle)
        {:reply, {:ok, job}, publish(state, bundle, job)}

      true ->
        {:reply, {:error, :invalid_command}, state}
    end
  end

  @impl true
  def handle_cast({:progress, bundle, done, total}, state) do
    case state.jobs[bundle] do
      %{state: :running} = job ->
        {:noreply, publish(state, bundle, %{job | done: done, total: total})}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, finish(state, ref, {:error, :interrupted})}

  defp perform(id, action, report) do
    progress = fn n, total ->
      if rem(n, 10) == 0 or n == total,
        do: GenServer.cast(__MODULE__, {:progress, id, n, total})
    end

    with {:ok, store} <- Backup.target() do
      case action do
        :export -> Backup.export(id, store, progress)
        :verify -> Backup.verify(store, report.id, progress)
      end
    end
  end

  defp finish(state, ref, result) do
    {bundle, tasks} = Map.pop!(state.tasks, ref)
    current = state.jobs[bundle]

    job =
      case result do
        {:ok, report} ->
          %{state: if(current.action == :export, do: :completed, else: :verified), report: report}

        {:error, reason} ->
          %{state: :failed, report: current.report, error: category(reason)}
      end

    publish(%{state | tasks: tasks}, bundle, job)
  end

  defp category(reason)
       when reason in [:source_changed, :checksum_mismatch, :invalid_backup_manifest],
       do: reason

  defp category({:backup_s3, status}) when is_integer(status), do: {:backup_s3, status}
  defp category(_), do: :unavailable

  defp publish(state, bundle, job) do
    Phoenix.PubSub.broadcast(GSMLG.PubSub, @topic, {:knowledge_backup, bundle, job})
    put_in(state.jobs[bundle], job)
  end
end
