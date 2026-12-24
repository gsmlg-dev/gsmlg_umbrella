defmodule GSMLG.AdminWeb.CommanderLive.Components do
  @moduledoc """
  Shared components for the Commander Management LiveViews.

  Contains reusable UI components like badges, cards, and status indicators.
  """

  use Phoenix.Component

  import DuskmoonPhoenix.Component.Icon.Original, only: [dm_icon: 1]

  @doc """
  Renders a status badge for commander status.
  """
  attr :status, :atom, required: true
  attr :size, :string, default: "normal"

  def status_badge(assigns) do
    {bg_color, text_color, label} =
      case assigns.status do
        :running ->
          {"bg-green-100 dark:bg-green-900", "text-green-800 dark:text-green-200", "Active"}

        :attached ->
          {"bg-green-100 dark:bg-green-900", "text-green-800 dark:text-green-200", "Attached"}

        :detached ->
          {"bg-yellow-100 dark:bg-yellow-900", "text-yellow-800 dark:text-yellow-200", "Detached"}

        :initializing ->
          {"bg-blue-100 dark:bg-blue-900", "text-blue-800 dark:text-blue-200", "Pending"}

        :closing ->
          {"bg-red-100 dark:bg-red-900", "text-red-800 dark:text-red-200", "Closing"}

        :closed ->
          {"bg-gray-100 dark:bg-gray-700", "text-gray-800 dark:text-gray-200", "Closed"}

        # Token statuses
        :active ->
          {"bg-green-100 dark:bg-green-900", "text-green-800 dark:text-green-200", "Active"}

        :unused ->
          {"bg-yellow-100 dark:bg-yellow-900", "text-yellow-800 dark:text-yellow-200", "Unused"}

        :expired ->
          {"bg-red-100 dark:bg-red-900", "text-red-800 dark:text-red-200", "Expired"}

        :revoked ->
          {"bg-gray-100 dark:bg-gray-700", "text-gray-500 dark:text-gray-400", "Revoked"}

        _ ->
          {"bg-gray-100 dark:bg-gray-700", "text-gray-800 dark:text-gray-200",
           to_string(assigns.status)}
      end

    size_class =
      case assigns.size do
        "small" -> "px-2 py-0.5 text-xs"
        "large" -> "px-4 py-1 text-sm"
        _ -> "px-2.5 py-0.5 text-xs"
      end

    assigns =
      assigns
      |> assign(:bg_color, bg_color)
      |> assign(:text_color, text_color)
      |> assign(:label, label)
      |> assign(:size_class, size_class)

    ~H"""
    <span class={"inline-flex items-center rounded-full font-medium #{@size_class} #{@bg_color} #{@text_color}"}>
      {@label}
    </span>
    """
  end

  @doc """
  Renders a capability badge.
  """
  attr :capability, :atom, required: true
  attr :enabled, :boolean, default: true

  def capability_badge(assigns) do
    label =
      case assigns.capability do
        :shell -> "Shell"
        :files -> "Files"
        :processes -> "Processes"
        :system_info -> "System"
        :logs -> "Logs"
        :metrics -> "Metrics"
        :services -> "Services"
        _ -> to_string(assigns.capability)
      end

    assigns = assign(assigns, :label, label)

    ~H"""
    <span
      class={"inline-flex items-center px-2 py-1 rounded text-xs font-medium " <>
        if @enabled do
          "bg-blue-100 dark:bg-blue-900 text-blue-800 dark:text-blue-200"
        else
          "bg-gray-100 dark:bg-gray-700 text-gray-500 dark:text-gray-400"
        end}
      title={@label}
    >
      <.dm_icon name={capability_icon(@capability)} class="w-3 h-3 mr-1" />
      {@label}
    </span>
    """
  end

  @doc """
  Renders a tag list.
  """
  attr :tags, :list, required: true
  attr :max, :integer, default: nil

  def tag_list(assigns) do
    tags =
      if assigns.max do
        Enum.take(assigns.tags, assigns.max)
      else
        assigns.tags
      end

    remaining = length(assigns.tags) - length(tags)
    assigns = assign(assigns, displayed_tags: tags, remaining: remaining)

    ~H"""
    <div class="flex flex-wrap gap-1">
      <%= for tag <- @displayed_tags do %>
        <span class="px-2 py-0.5 bg-gray-100 dark:bg-gray-700 text-gray-700 dark:text-gray-300 text-xs rounded">
          {tag}
        </span>
      <% end %>
      <%= if @remaining > 0 do %>
        <span class="px-2 py-0.5 text-gray-500 dark:text-gray-400 text-xs">
          +{@remaining} more
        </span>
      <% end %>
      <%= if @tags == [] do %>
        <span class="text-gray-400 dark:text-gray-500 text-xs">-</span>
      <% end %>
    </div>
    """
  end

  @doc """
  Renders a stats card.
  """
  attr :title, :string, required: true
  attr :value, :any, required: true
  attr :subtitle, :string, default: nil
  attr :color, :string, default: "blue"
  attr :icon, :string, default: nil

  def stats_card(assigns) do
    color_classes = %{
      "blue" => "bg-blue-500",
      "green" => "bg-green-500",
      "yellow" => "bg-yellow-500",
      "red" => "bg-red-500",
      "purple" => "bg-purple-500",
      "gray" => "bg-gray-500"
    }

    color_class = Map.get(color_classes, assigns.color, "bg-blue-500")
    assigns = assign(assigns, :color_class, color_class)

    ~H"""
    <div class="bg-white dark:bg-gray-800 rounded-lg shadow-md p-6">
      <div class="flex items-center">
        <%= if @icon do %>
          <div class={"flex-shrink-0 p-3 rounded-lg #{@color_class}"}>
            <.dm_icon name={@icon} class="w-6 h-6 text-white" />
          </div>
        <% end %>
        <div class={if @icon, do: "ml-4", else: ""}>
          <p class="text-sm font-medium text-gray-500 dark:text-gray-400">{@title}</p>
          <p class="text-2xl font-bold text-gray-900 dark:text-white">{@value}</p>
          <%= if @subtitle do %>
            <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">{@subtitle}</p>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Renders a commander row for list views.
  """
  attr :commander, :map, required: true
  attr :selected, :boolean, default: false

  slot :actions

  def commander_row(assigns) do
    ~H"""
    <tr class="hover:bg-gray-50 dark:hover:bg-gray-700">
      <td class="px-6 py-4 whitespace-nowrap">
        <div class="flex items-center">
          <div class={"w-2 h-2 rounded-full mr-3 " <>
            case @commander.status do
              s when s in [:running, :attached] -> "bg-green-500"
              :detached -> "bg-yellow-500"
              :initializing -> "bg-blue-500"
              _ -> "bg-gray-400"
            end}>
          </div>
          <div>
            <div class="text-sm font-medium text-gray-900 dark:text-white">
              {@commander.hostname}
            </div>
            <div class="text-xs text-gray-500 dark:text-gray-400">
              {@commander.id}
            </div>
          </div>
        </div>
      </td>
      <td class="px-6 py-4 whitespace-nowrap">
        <.status_badge status={@commander.status} />
      </td>
      <td class="px-6 py-4">
        <.tag_list tags={@commander.tags} max={3} />
      </td>
      <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
        {format_time_ago(@commander.connected_at)}
      </td>
      <td class="px-6 py-4 whitespace-nowrap text-sm">
        {render_slot(@actions)}
      </td>
    </tr>
    """
  end

  @doc """
  Renders an empty state placeholder.
  """
  attr :title, :string, default: "No data"
  attr :description, :string, default: nil
  attr :icon, :string, default: "ui:inbox"

  slot :actions

  def empty_state(assigns) do
    ~H"""
    <div class="text-center py-12">
      <.dm_icon name={@icon} class="mx-auto h-12 w-12 text-gray-400" />
      <h3 class="mt-2 text-lg font-medium text-gray-900 dark:text-white">{@title}</h3>
      <%= if @description do %>
        <p class="mt-1 text-gray-500 dark:text-gray-400">{@description}</p>
      <% end %>
      <%= if @actions != [] do %>
        <div class="mt-6">
          {render_slot(@actions)}
        </div>
      <% end %>
    </div>
    """
  end

  def capability_icon(:shell), do: "ui:terminal"
  def capability_icon(:files), do: "ui:folder"
  def capability_icon(:processes), do: "ui:cpu"
  def capability_icon(:system_info), do: "ui:info-circle"
  def capability_icon(:logs), do: "ui:logs"
  def capability_icon(:metrics), do: "ui:chart-bar"
  def capability_icon(:services), do: "ui:settings"
  def capability_icon(:browser_control), do: "ui:globe"
  def capability_icon(:resize), do: "ui:expand"
  def capability_icon(_), do: "ui:help-circle"

  # Helper Functions

  defp format_time_ago(nil), do: "-"

  defp format_time_ago(ts) when is_integer(ts) do
    DateTime.from_unix!(div(ts, 1000))
    |> do_format_time_ago()
  end

  defp format_time_ago(%DateTime{} = dt), do: do_format_time_ago(dt)
  defp format_time_ago(_), do: "-"

  defp do_format_time_ago(datetime) do
    diff = DateTime.diff(DateTime.utc_now(), datetime, :second)

    cond do
      diff < 60 -> "Just now"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86400 -> "#{div(diff, 3600)}h ago"
      diff < 604_800 -> "#{div(diff, 86400)}d ago"
      true -> Calendar.strftime(datetime, "%b %d")
    end
  end
end
