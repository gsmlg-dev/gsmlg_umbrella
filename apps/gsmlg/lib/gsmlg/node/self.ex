defmodule GSMLG.Node.Self do
  use GenServer
  alias GSMLG.Node.Self
  require Logger

  def start_link(_) do
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  def start do
    GenServer.call(__MODULE__, :start)
  end

  def stop do
    GenServer.call(__MODULE__, :stop)
  end

  def set_cookie(cookie) do
    if identity_locked?(), do: {:error, :identity_locked}, else: Node.set_cookie(cookie)
  end

  def connect(target) do
    if identity_locked?(), do: {:error, :identity_locked}, else: Node.connect(target)
  end

  def disconnect(target) do
    if identity_locked?(), do: {:error, :identity_locked}, else: Node.disconnect(target)
  end

  @doc """
  get node state
  """
  def get_state do
    case GenServer.call(__MODULE__, :get_state) do
      {:ok, state} -> state
      _ -> nil
    end
  end

  def host() do
    hostname = System.get_env("HOSTNAME", "127.0.0.1")
    host = System.get_env("POD_IP", hostname)
    "#{host}"
  end

  @doc """
  node name, used by Node.start
  """
  def name do
    :"#{GSMLG.name()}@#{host()}"
  end

  def init(_init) do
    state = node_start(%{alive?: Node.alive?(), self: Node.self(), pid: nil, restart?: true})
    Process.send_after(__MODULE__, :keep_alive, 60000)
    {:ok, state}
  end

  def handle_call(:start, _from, state) do
    if lifecycle_locked?() do
      {:reply, {:error, :identity_locked}, state}
    else
      newState = Self.node_start(state)
      {:reply, {:ok, newState}, newState}
    end
  end

  def handle_call(:stop, _from, state) do
    if lifecycle_locked?() do
      {:reply, {:error, :identity_locked}, state}
    else
      newState = Self.node_stop(state)
      {:reply, {:ok, newState}, newState}
    end
  end

  def handle_call(:get_state, _from, state) do
    {:reply, {:ok, state}, state}
  end

  def handle_info(:keep_alive, state) do
    newState =
      case {Map.fetch!(state, :restart?), Map.fetch!(state, :alive?)} do
        {true, false} ->
          Self.node_start(state)

        _ ->
          broadcast("node:lobby", "node_info", %{
            name: Node.self(),
            isAlive: Node.alive?(),
            from: Self.name()
          })

          state
      end

    Process.send_after(__MODULE__, :keep_alive, 60000)
    {:noreply, newState}
  end

  def node_start(state) do
    if lifecycle_locked?() do
      Map.put(state, :restart?, false)
    else
      start_distribution(state)
    end
  end

  defp start_distribution(state) do
    pid =
      case Node.start(Self.name()) do
        {:ok, pid} ->
          pid

        {:error, {:already_started, pid}} ->
          pid

        {:error, reason} ->
          Logger.warning("Failed to run Node.start(#{Self.name()})",
            node_name: Self.name(),
            reason: reason
          )

          nil
      end

    newState =
      state
      |> Map.put(:alive?, Node.alive?())
      |> Map.put(:self, Node.self())
      |> Map.put(:pid, pid)
      |> Map.put(:restart?, true)

    broadcast("node:lobby", "node_start", %{
      name: Node.self(),
      isAlive: Node.alive?(),
      from: Self.name()
    })

    newState
  end

  def node_stop(state) do
    if lifecycle_locked?() do
      state
    else
      stop_distribution(state)
    end
  end

  defp stop_distribution(state) do
    Node.stop()

    newState =
      state
      |> Map.put(:alive?, Node.alive?())
      |> Map.put(:self, Node.self())
      |> Map.put(:pid, nil)
      |> Map.put(:restart?, false)

    broadcast("node:lobby", "node_stop", %{
      name: Node.self(),
      isAlive: Node.alive?(),
      from: Self.name()
    })

    newState
  end

  def identity_locked?, do: Application.get_env(:gsmlg, :node_identity_locked, false)

  def lifecycle_locked? do
    identity_locked?() or Application.get_env(:gsmlg, :node_lifecycle_locked, false)
  end

  def broadcast(room, event, opts) do
    try do
      GSMLG.Web.Endpoint.broadcast(room, event, opts)
    rescue
      _ ->
        Logger.error("Failed to broadcast to GSMLG.Web.Endpoint",
          room: room,
          event: event,
          opts: opts
        )
    end
  end
end
