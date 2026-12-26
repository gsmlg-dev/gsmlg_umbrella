defmodule GSMLG.AdminWeb.CaddyLive.ServerLive do
  @moduledoc """
  Caddy server control: start/stop/restart, health checks, and server info.
  """
  use GSMLG.AdminWeb, :live_view

  alias GSMLG.AdminWeb.Layouts

  @impl true
  def mount(_params, _session, socket) do
    mode = Application.get_env(:caddy, :mode, :external)
    admin_url = Application.get_env(:caddy, :admin_url, "http://localhost:2019")

    reload_caddy_modules()

    socket =
      socket
      |> assign(:mode, mode)
      |> assign(:admin_url, admin_url)
      |> assign(:status, :unknown)
      |> assign(:server_info, nil)
      |> assign(:commands, load_commands())
      |> assign(:page_title, "Caddy Server Control")
      |> assign(:active_menu, "caddy_server")
      |> load_server_status()
      |> load_server_info()

    {:ok, socket}
  end

  @impl true
  def handle_event("check_status", _params, socket) do
    {:noreply, load_server_status(socket)}
  end

  @impl true
  def handle_event("health_check", _params, socket) do
    socket =
      try do
        Caddy.Server.External.health_check()
        put_flash(socket, :info, "API health check triggered")
      rescue
        e -> put_flash(socket, :error, "Health check failed: #{Exception.message(e)}")
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("execute_command", %{"command" => command}, socket) do
    command_atom = String.to_existing_atom(command)

    socket =
      try do
        case Caddy.Server.execute_command(command_atom) do
          {:ok, output} ->
            msg = if output == "", do: "Command '#{command}' executed successfully", else: output

            socket
            |> put_flash(:info, msg)
            |> load_server_status()

          {:error, reason} ->
            put_flash(socket, :error, format_command_error(reason))
        end
      rescue
        e -> put_flash(socket, :error, "Command execution failed: #{Exception.message(e)}")
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("restart_server", _params, socket) do
    socket =
      try do
        case Caddy.restart_server() do
          :ok ->
            socket
            |> assign(:error, nil)
            |> put_flash(:info, "Server restarted successfully")
            |> load_server_status()
            |> load_server_info()

          {:ok, _} ->
            socket
            |> assign(:error, nil)
            |> put_flash(:info, "Server restarted successfully")
            |> load_server_status()
            |> load_server_info()

          {:error, reason} ->
            assign(socket, :error, "Restart failed: #{inspect(reason)}")
        end
      rescue
        e -> assign(socket, :error, "Restart failed: #{Exception.message(e)}")
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("stop_server", _params, socket) do
    socket =
      try do
        case Caddy.stop() do
          :ok ->
            socket
            |> assign(:error, nil)
            |> put_flash(:info, "Server stopped successfully")
            |> load_server_status()

          {:error, reason} ->
            assign(socket, :error, "Stop failed: #{inspect(reason)}")
        end
      rescue
        e -> assign(socket, :error, "Stop failed: #{Exception.message(e)}")
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("refresh_server_info", _params, socket) do
    {:noreply, load_server_info(socket)}
  end

  defp load_server_status(socket) do
    status =
      try do
        Caddy.Server.check_status()
      rescue
        _ -> :unknown
      catch
        :exit, _ -> :unknown
      end

    assign(socket, :status, status)
  end

  defp load_server_info(socket) do
    server_info =
      try do
        case Caddy.Admin.Api.server_info() do
          {:ok, info} -> info
          _ -> nil
        end
      rescue
        _ -> nil
      catch
        :exit, _ -> nil
      end

    assign(socket, :server_info, server_info)
  end

  defp reload_caddy_modules do
    for mod <- [Caddy.Admin.Request, Caddy.Server.External] do
      :code.soft_purge(mod)
      :code.load_file(mod)
    end
  end

  defp load_commands do
    cmds = Application.get_env(:caddy, :commands, [])

    %{
      start: Keyword.get(cmds, :start, ""),
      stop: Keyword.get(cmds, :stop, ""),
      restart: Keyword.get(cmds, :restart, ""),
      health_check: Keyword.get(cmds, :health_check, "")
    }
  end

  defp format_command_error({:command_failed, exit_code, output}) do
    msg = String.trim(output)
    if msg == "", do: "Command failed (exit #{exit_code})", else: "Exit #{exit_code}: #{msg}"
  end

  defp format_command_error({:command_not_configured, cmd}) do
    "Command not configured: #{cmd}. Set it in Dashboard Settings."
  end

  defp format_command_error({:command_error, reason}), do: "Command error: #{inspect(reason)}"
  defp format_command_error(:empty_command), do: "Command string is empty"
  defp format_command_error(:embedded_mode), do: "Not available in embedded mode"
  defp format_command_error(reason), do: inspect(reason)

  defp status_badge_class(:running), do: "badge-success"
  defp status_badge_class(:stopped), do: "badge-error"
  defp status_badge_class(:unknown), do: "badge-warning"
  defp status_badge_class(_), do: "badge-ghost"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page_title={@page_title} active_menu={@active_menu}>
      <div class="p-6 space-y-6">
        <div class="flex items-center justify-between">
          <h1 class="text-3xl font-bold">Server Control</h1>
          <div class={[
            "badge badge-lg",
            if(@mode == :external, do: "badge-primary", else: "badge-secondary")
          ]}>
            Mode: {@mode}
          </div>
        </div>

        <div class="card bg-base-100 shadow">
          <div class="card-body">
            <h2 class="card-title">Server Status</h2>
            <div class="flex items-center gap-4">
              <div class={["badge badge-lg", status_badge_class(@status)]}>
                {String.upcase(to_string(@status))}
              </div>
              <button class="btn btn-sm btn-outline" phx-click="check_status">
                Refresh Status
              </button>
            </div>
          </div>
        </div>

        <%= if @mode == :external do %>
          <div class="card bg-base-100 shadow">
            <div class="card-body space-y-4">
              <h2 class="card-title">External Mode Controls</h2>
              <div>
                <div class="text-sm font-semibold mb-1">Admin URL</div>
                <div class="badge badge-outline font-mono">{@admin_url}</div>
              </div>
              <div class="divider">Lifecycle Commands</div>
              <div class="flex gap-2 flex-wrap items-center">
                <button
                  class="btn btn-success btn-sm"
                  phx-click="execute_command"
                  phx-value-command="start"
                  disabled={@commands.start == ""}
                  title={
                    if @commands.start == "",
                      do: "Not configured — set in Dashboard Settings",
                      else: @commands.start
                  }
                >
                  <.dm_icon name="ui:play" variant="solid" class="size-4" /> Start
                </button>
                <button
                  class="btn btn-error btn-sm"
                  phx-click="execute_command"
                  phx-value-command="stop"
                  disabled={@commands.stop == ""}
                  title={
                    if @commands.stop == "",
                      do: "Not configured — set in Dashboard Settings",
                      else: @commands.stop
                  }
                >
                  <.dm_icon name="ui:stop" variant="solid" class="size-4" /> Stop
                </button>
                <button
                  class="btn btn-warning btn-sm"
                  phx-click="execute_command"
                  phx-value-command="restart"
                  disabled={@commands.restart == ""}
                  title={
                    if @commands.restart == "",
                      do: "Not configured — set in Dashboard Settings",
                      else: @commands.restart
                  }
                >
                  <.dm_icon name="ui:restart" class="size-4" /> Restart
                </button>
                <.link
                  navigate={~p"/caddy/server/settings"}
                  class="btn btn-ghost btn-sm gap-1 text-base-content/50"
                >
                  <.dm_icon name="ui:settings" class="size-4" /> Settings
                </.link>
              </div>
              <div class="divider">Health & Diagnostics</div>
              <div class="flex gap-2 flex-wrap items-center">
                <button class="btn btn-info btn-sm" phx-click="health_check">
                  <.dm_icon name="ui:stethoscope" class="size-4" /> API Health Check
                </button>
                <button
                  class="btn btn-info btn-sm btn-outline"
                  phx-click="execute_command"
                  phx-value-command="health_check"
                  disabled={@commands.health_check == ""}
                  title={
                    if @commands.health_check == "",
                      do: "Not configured — set in Dashboard Settings",
                      else: @commands.health_check
                  }
                >
                  <.dm_icon name="ui:terminal" class="size-4" /> Run Health Check Command
                </button>
              </div>
            </div>
          </div>
        <% else %>
          <div class="card bg-base-100 shadow">
            <div class="card-body space-y-4">
              <h2 class="card-title">Embedded Mode Controls</h2>
              <div class="flex gap-2 flex-wrap">
                <button class="btn btn-warning btn-sm" phx-click="restart_server">
                  <.dm_icon name="ui:restart" class="size-4" /> Restart Server
                </button>
                <button class="btn btn-error btn-sm" phx-click="stop_server">
                  <.dm_icon name="ui:stop" variant="solid" class="size-4" /> Stop Server
                </button>
              </div>
            </div>
          </div>
        <% end %>

        <div class="card bg-base-100 shadow">
          <div class="card-body">
            <div class="flex items-center justify-between">
              <h2 class="card-title">
                <.dm_icon name="ui:info-circle" class="size-5 text-primary" /> Server Information
              </h2>
              <button class="btn btn-sm btn-outline" phx-click="refresh_server_info">
                <.dm_icon name="ui:refresh" class="size-4" /> Refresh
              </button>
            </div>
            <%= if @server_info do %>
              <pre class="bg-base-200 p-4 rounded-lg text-xs overflow-auto max-h-96">{Jason.encode!(@server_info, pretty: true)}</pre>
            <% else %>
              <div class="text-center py-8 text-base-content/50">
                <p>No server information available.</p>
                <p class="text-sm">Server may not be running or Admin API may be unreachable.</p>
              </div>
            <% end %>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
