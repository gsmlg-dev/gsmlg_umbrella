defmodule GSMLG.AdminWeb.Live.Hooks.ThemeSwitcher do
  @moduledoc """
  Handles the shared app bar's theme notification for connected admin pages.
  DuskMoon applies the theme and saves the preference in the browser.
  """

  import Phoenix.LiveView, only: [attach_hook: 4]

  def on_mount(:default, _params, _session, socket) do
    {:cont, attach_hook(socket, :theme_switcher, :handle_event, &handle_event/3)}
  end

  defp handle_event("theme_changed", _params, socket), do: {:halt, socket}
  defp handle_event(_event, _params, socket), do: {:cont, socket}
end
