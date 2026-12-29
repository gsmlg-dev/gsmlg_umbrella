defmodule GSMLG.AdminWeb.AdminMenu do
  @moduledoc """
  Central menu tree for the authenticated admin shell.

  The rendered navigation is intentionally three levels deep:
  section, group, and item.
  """

  @sections [
    %{
      id: "dashboard",
      title: "Dashboard",
      groups: [
        %{
          id: "dashboard_overview",
          title: "Overview",
          items: [
            %{
              id: "admin_home",
              icon: "brand:gsmlg-umbrella-admin-web",
              label: "Admin Home",
              path: "/"
            },
            %{
              id: "live_dashboard",
              icon: "ui:chart-bar",
              label: "Live Dashboard",
              path: "/dashboard"
            }
          ]
        }
      ]
    },
    %{
      id: "content",
      title: "Content",
      groups: [
        %{
          id: "users",
          title: "Users",
          items: [
            %{id: "user_list", icon: "ui:users", label: "User List", path: "/users"},
            %{
              id: "user_token_list",
              icon: "ui:account-token",
              label: "User Tokens",
              path: "/user_tokens"
            }
          ]
        },
        %{
          id: "blogs",
          title: "Blogs",
          items: [
            %{id: "blog_list", icon: "ui:file-text", label: "Blog List", path: "/blogs"},
            %{id: "blog_import", icon: "ui:import", label: "Import", path: "/blogs/import"},
            %{
              id: "blog_new",
              icon: "ui:file-add",
              label: "New Blog",
              path: "/blogs/new"
            },
            %{
              id: "blog_settings",
              icon: "ui:settings",
              label: "Settings",
              path: "/blogs/settings"
            }
          ]
        },
        %{
          id: "gao_knowledge",
          title: "Gao Knowledge",
          items: [
            %{
              id: "gao_knowledge_files",
              icon: "brand:gsmlg-umbrella-gao-knowledge",
              label: "Library",
              path: "/gao_knowledge"
            }
          ]
        },
        %{
          id: "integrations",
          title: "Integrations",
          items: [
            %{id: "web_push_list", icon: "ui:bell", label: "Web Push", path: "/web_push"},
            %{
              id: "api_providers",
              icon: "ui:puzzle",
              label: "API Providers",
              path: "/api_providers"
            },
            %{id: "github", icon: "ui:git-repository", label: "Github", path: "/github"}
          ]
        }
      ]
    },
    %{
      id: "service",
      title: "Service",
      groups: [
        %{
          id: "cluster",
          title: "Cluster",
          items: [
            %{
              id: "node_management",
              icon: "ui:hub",
              label: "Node Management",
              path: "/node_management"
            }
          ]
        },
        %{
          id: "command_platform",
          title: "Command Platform",
          items: [
            %{
              id: "commander_list",
              icon: "brand:gsmlg-umbrella-commander",
              label: "Commanders",
              path: "/commander/list"
            },
            %{
              id: "commander_tokens",
              icon: "ui:key",
              label: "Agent Tokens",
              path: "/commander/tokens"
            }
          ]
        },
        %{
          id: "browser_control",
          title: "Browser Control",
          items: [
            %{
              id: "browser_dashboard",
              icon: "brand:gsmlg-umbrella-browser",
              label: "Dashboard",
              path: "/browser",
              exact: true
            },
            %{
              id: "browser_nodes",
              icon: "brand:gsmlg-umbrella-browser-agent",
              label: "Nodes",
              path: "/browser/nodes"
            },
            %{
              id: "browser_profiles",
              icon: "ui:user",
              label: "Profiles",
              path: "/browser/profiles"
            },
            %{
              id: "browser_sessions",
              icon: "ui:monitor",
              label: "Sessions",
              path: "/browser/sessions"
            },
            %{
              id: "browser_jobs",
              icon: "ui:briefcase",
              label: "Jobs",
              path: "/browser/jobs"
            },
            %{
              id: "browser_settings",
              icon: "ui:settings",
              label: "Settings",
              path: "/browser/settings"
            }
          ]
        },
        %{
          id: "scout",
          title: "Scout",
          items: [
            %{
              id: "scout_dashboard",
              icon: "brand:gsmlg-umbrella-scout-server",
              label: "Scout Dashboard",
              path: "/scout"
            }
          ]
        },
        %{
          id: "storage",
          title: "Storage",
          items: [
            %{
              id: "storage_files",
              icon: "ui:folder",
              label: "File Browser",
              path: "/storage"
            },
            %{
              id: "storage_config",
              icon: "ui:bucket",
              label: "S3 Configuration",
              path: "/storage/config"
            }
          ]
        }
      ]
    }
  ]

  def sections, do: @sections

  def enabled_items do
    Enum.reject(flat_items(), &Map.get(&1, :disabled, false))
  end

  def find_item!(id) do
    Enum.find(flat_items(), &(&1.id == id)) ||
      raise ArgumentError, "unknown admin menu item: #{inspect(id)}"
  end

  def find_group!(id) do
    Enum.find(flat_groups(), &(&1.id == id)) ||
      raise ArgumentError, "unknown admin menu group: #{inspect(id)}"
  end

  def active?(item, active_menu) do
    is_binary(active_menu) and active_menu != "" and item.id == active_menu
  end

  def active_id(active_menu, _path) when is_binary(active_menu) and active_menu != "" do
    active_menu
  end

  def active_id(_active_menu, path) when is_binary(path) and path != "" do
    case item_for_path(path) do
      nil -> nil
      item -> item.id
    end
  end

  def active_id(_active_menu, _path), do: nil

  def group_open?(group, active_menu) do
    Enum.any?(group.items, &active?(&1, active_menu))
  end

  defp flat_groups do
    @sections
    |> Enum.flat_map(& &1.groups)
  end

  defp flat_items do
    @sections
    |> Enum.flat_map(& &1.groups)
    |> Enum.flat_map(& &1.items)
  end

  defp item_for_path(path) do
    enabled_items()
    |> Enum.filter(&path_matches?(&1, path))
    |> Enum.sort_by(&String.length(&1.path), :desc)
    |> List.first()
  end

  defp path_matches?(%{path: nil}, _path), do: false
  defp path_matches?(%{path: "/"}, path), do: path == "/"
  defp path_matches?(%{path: item_path, exact: true}, path), do: path == item_path

  defp path_matches?(%{path: item_path}, path),
    do: path == item_path or String.starts_with?(path, item_path <> "/")
end
