defmodule GSMLG.AdminWeb.CaddyLive.RuntimeLive do
  @moduledoc """
  Caddy runtime configuration browser — navigate, inspect, apply JSON patches,
  and rollback the live Caddy instance's configuration.
  """
  use GSMLG.AdminWeb, :live_view

  alias GSMLG.AdminWeb.Layouts

  @impl true
  def mount(_params, _session, socket) do
    enabled = Application.get_env(:caddy, :start, false)
    {config, error} = if enabled, do: fetch_config(""), else: {nil, nil}

    {:ok,
     assign(socket,
       page_title: "Caddy Runtime Config",
       active_menu: "caddy_runtime",
       current_path: "",
       config: config,
       error: error,
       enabled: enabled,
       apply_json: "",
       apply_result: nil
     )}
  end

  @impl true
  def handle_event("browse", %{"path" => path}, socket) do
    path = String.trim(path, "/")
    {config, error} = fetch_config(path)

    {:noreply,
     assign(socket, current_path: path, config: config, error: error, apply_result: nil)}
  end

  @impl true
  def handle_event("browse_root", _params, socket) do
    {config, error} = fetch_config("")
    {:noreply, assign(socket, current_path: "", config: config, error: error, apply_result: nil)}
  end

  @impl true
  def handle_event("navigate", %{"path" => path}, socket) do
    {config, error} = fetch_config(path)

    {:noreply,
     assign(socket, current_path: path, config: config, error: error, apply_result: nil)}
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    if socket.assigns.enabled do
      {config, error} = fetch_config(socket.assigns.current_path)
      {:noreply, assign(socket, config: config, error: error)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("rollback", _params, socket) do
    result =
      try do
        Caddy.rollback()
      rescue
        e -> {:error, Exception.message(e)}
      catch
        :exit, _ -> {:error, "Caddy service unavailable"}
      end

    {config, error} = fetch_config(socket.assigns.current_path)

    socket =
      case result do
        :ok -> put_flash(socket, :info, "Rollback successful")
        {:error, reason} -> put_flash(socket, :error, "Rollback failed: #{inspect(reason)}")
      end

    {:noreply, assign(socket, config: config, error: error)}
  end

  @impl true
  def handle_event("apply_json", %{"json" => json_text}, socket) do
    result =
      try do
        decoded = Jason.decode!(json_text)
        path = socket.assigns.current_path

        if path == "",
          do: Caddy.apply_runtime_config(decoded),
          else: Caddy.apply_runtime_config(path, decoded)
      rescue
        e -> {:error, Exception.message(e)}
      catch
        :exit, _ -> {:error, "Caddy service unavailable"}
      end

    {config, error} = fetch_config(socket.assigns.current_path)

    {:noreply,
     assign(socket, apply_json: json_text, apply_result: result, config: config, error: error)}
  end

  defp fetch_config("") do
    try do
      case Caddy.get_runtime_config() do
        {:ok, config} -> {config, nil}
        {:error, reason} -> {nil, reason}
      end
    rescue
      e -> {nil, Exception.message(e)}
    catch
      :exit, _ -> {nil, "Caddy service unavailable"}
    end
  end

  defp fetch_config(path) do
    try do
      case Caddy.get_runtime_config(path) do
        {:ok, config} -> {config, nil}
        {:error, reason} -> {nil, reason}
      end
    rescue
      e -> {nil, Exception.message(e)}
    catch
      :exit, _ -> {nil, "Caddy service unavailable"}
    end
  end

  defp breadcrumbs(path) do
    segments = String.split(path, "/", trim: true)

    segments
    |> Enum.scan("", fn segment, acc ->
      if acc == "", do: segment, else: acc <> "/" <> segment
    end)
    |> Enum.zip(segments)
    |> Enum.map(fn {full_path, segment} -> {segment, full_path} end)
  end

  defp format_json(data) when is_map(data) or is_list(data) do
    Jason.encode!(data, pretty: true)
  end

  defp format_json(data), do: inspect(data, pretty: true)

  defp format_error(:caddy_not_available) do
    admin_url = Application.get_env(:caddy, :admin_url, "http://localhost:2019")
    "Caddy is not reachable at #{admin_url}"
  end

  defp format_error(:not_found), do: "No configuration found at this path"
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page_title={@page_title} active_menu={@active_menu}>
      <div class="p-6 space-y-6">
        <div class="flex items-center justify-between">
          <h1 class="text-3xl font-bold">Runtime Configuration</h1>
          <div class="flex gap-2">
            <button phx-click="rollback" class="btn btn-warning btn-sm" disabled={not @enabled}>
              <.dm_icon name="ui:undo" class="size-4" /> Rollback
            </button>
            <button phx-click="refresh" class="btn btn-primary btn-sm">
              <.dm_icon name="ui:refresh" class="size-4" /> Refresh
            </button>
          </div>
        </div>

        <%= if not @enabled do %>
          <div class="alert alert-warning">
            <.dm_icon name="ui:warning-triangle" class="size-6 shrink-0" />
            <div>
              <p class="font-semibold">Caddy module is disabled</p>
              <p class="text-sm mt-1">
                Enable Caddy on the <.link navigate={~p"/caddy"} class="link">Dashboard</.link>
                to browse and manage the live runtime configuration.
              </p>
            </div>
          </div>
        <% else %>
          <div class="card bg-base-100 shadow">
            <div class="card-body p-4">
              <form phx-submit="browse" class="flex gap-2">
                <input
                  type="text"
                  name="path"
                  value={@current_path}
                  placeholder="e.g. apps/http/servers"
                  class="input input-bordered flex-1 font-mono text-sm"
                />
                <button type="submit" class="btn btn-primary btn-sm">Browse</button>
                <button type="button" phx-click="browse_root" class="btn btn-ghost btn-sm">
                  Root
                </button>
              </form>
              <div :if={@current_path != ""} class="flex items-center gap-1 text-sm mt-2">
                <button phx-click="browse_root" class="link link-primary">/</button>
                <%= for {segment, path} <- breadcrumbs(@current_path) do %>
                  <span class="text-base-content/40">/</span>
                  <button phx-click="navigate" phx-value-path={path} class="link link-primary">
                    {segment}
                  </button>
                <% end %>
              </div>
            </div>
          </div>

          <div :if={@error} class="alert alert-error">
            <.dm_icon name="ui:warning-triangle" class="size-5" />
            <span>{format_error(@error)}</span>
          </div>

          <div :if={@config} class="card bg-base-100 shadow">
            <div class="card-body p-4">
              <h3 class="card-title text-sm">
                Configuration
                <span :if={@current_path != ""} class="font-mono text-primary">/{@current_path}</span>
                <span :if={@current_path == ""} class="font-mono text-primary">/</span>
              </h3>
              <pre class="bg-base-200 rounded-lg p-4 overflow-auto max-h-96 text-sm font-mono">{format_json(@config)}</pre>
            </div>
          </div>

          <div class="card bg-base-100 shadow">
            <div class="card-body p-4">
              <h3 class="card-title text-sm">Apply JSON Config</h3>
              <p class="text-xs text-base-content/60">
                Apply JSON directly to the running Caddy instance
                <span :if={@current_path != ""}>
                  at path <code class="font-mono text-primary">/{@current_path}</code>
                </span>
              </p>
              <form phx-submit="apply_json">
                <textarea
                  name="json"
                  rows="6"
                  class="textarea textarea-bordered w-full font-mono text-sm mt-2"
                  placeholder='{"key": "value"}'
                >{@apply_json}</textarea>
                <button type="submit" class="btn btn-warning btn-sm mt-2">
                  <.dm_icon name="ui:bolt" variant="solid" class="size-4" /> Apply to Caddy
                </button>
              </form>
              <div
                :if={@apply_result}
                class={[
                  "alert mt-2",
                  @apply_result == :ok && "alert-success",
                  @apply_result != :ok && "alert-error"
                ]}
              >
                <span>{inspect(@apply_result)}</span>
              </div>
            </div>
          </div>
        <% end %>
      </div>
    </Layouts.app>
    """
  end
end
