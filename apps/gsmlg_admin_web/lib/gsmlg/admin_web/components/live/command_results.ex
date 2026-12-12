defmodule GSMLG.AdminWeb.ComponentsLive.CommandResults do
  use GSMLG.AdminWeb, :live_component

  def mount(socket) do
    case Process.whereis(:CommandResultsView) do
      nil -> nil
      _ -> Process.unregister(:CommandResultsView)
    end

    Process.register(self(), :CommandResultsView)

    {:ok, socket}
  end

  def update(_assigns, socket) do
    socket = socket |> fetch_command_results()

    {:ok, socket}
  end

  def handle_info(:update_command_results, socket) do
    socket = socket |> fetch_command_results()
    {:noreply, socket}
  end

  def render(assigns) do
    ~H"""
    <div>
      <.data_grid
        id="command-results"
        label="Command results"
        data={@command_results}
        empty_message="No command results yet."
      >
        <:col :let={t} label="Commander">
          {t.commander}
        </:col>
        <:col :let={t} label="Command">
          {t.command}
        </:col>
        <:col :let={t} label="Code">
          {t.code}
        </:col>
        <:col :let={t} label="Output">
          <pre class="whitespace-pre-wrap break-words">{t.output}</pre>
        </:col>
      </.data_grid>
    </div>
    """
  end

  defp fetch_command_results(socket) do
    {:ok, command_results} = GSMLG.CommandPlatform.list_command_results()

    socket
    |> assign(:command_results, command_results)
  end
end
