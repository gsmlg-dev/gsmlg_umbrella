defmodule GSMLG.AdminWeb.Components.AdminNavigation do
  @moduledoc """
  Global authenticated admin navigation.
  """

  use GSMLG.AdminWeb, :html

  alias GSMLG.AdminWeb.AdminMenu

  attr :id, :string, default: "admin-sidebar"
  attr :collapsible, :boolean, default: true
  attr :active_menu, :string, default: nil
  attr :current_path, :string, default: nil
  attr :class, :any, default: nil

  def left_menu(assigns) do
    assigns =
      assigns
      |> assign(:storage_key, if(assigns.collapsible, do: "gsmlg:admin-sidebar-collapsed"))
      |> assign(:sections, AdminMenu.sections())
      |> assign(
        :resolved_active_menu,
        AdminMenu.active_id(assigns[:active_menu], assigns[:current_path])
      )

    ~H"""
    <script :if={@collapsible} data-sidebar-key={@storage_key}>
      // Apply the preference as the parser creates the menu, before app.js or LiveView runs.
      (() => {
        const script = document.currentScript;
        try {
          if (localStorage.getItem(script.dataset.sidebarKey) !== "true") return;
        } catch {
          return;
        }

        const observer = new MutationObserver(() => {
          const menu = script.nextElementSibling;
          if (!menu) return;
          menu.dataset.collapsed = "true";

          const toggle = menu.querySelector("[data-left-menu-toggle]");
          if (!toggle) return;
          observer.disconnect();
          toggle.setAttribute("aria-expanded", "false");
          toggle.setAttribute("aria-label", menu.dataset.expandLabel);
          toggle.title = menu.dataset.expandLabel;
        });
        observer.observe(script.parentElement, { childList: true, subtree: true });
      })();
    </script>
    <.dm_left_menu
      id={@id}
      collapsible={@collapsible}
      storage_key={@storage_key}
      active={@resolved_active_menu || ""}
      size="sm"
      nav_label="Admin navigation"
      class={[
        "admin-left-menu h-full bg-surface-container-low text-on-surface border-r border-outline-variant",
        !@collapsible && "w-72",
        @class
      ]}
    >
      <:menu :for={section <- @sections}>
        <div class="nested-menu-title" data-menu-section={section.id}>{section.title}</div>
        <.dm_left_menu_group
          :for={group <- section.groups}
          id={"#{@id}-#{group.id}"}
          data-menu-group={group.id}
          active={@resolved_active_menu || ""}
          open={AdminMenu.group_open?(group, @resolved_active_menu)}
        >
          <:title>{group.title}</:title>
          <:menu
            :for={item <- group.items}
            id={item.id}
            to={item.path}
            icon={item.icon}
            label={item.label}
            disabled={item[:disabled]}
          >
            {item.label}
          </:menu>
        </.dm_left_menu_group>
      </:menu>
    </.dm_left_menu>
    """
  end
end
