defmodule GSMLG.AdminWeb.AdminMenuTest do
  use ExUnit.Case, async: true

  alias GSMLG.AdminWeb.AdminMenu

  describe "sections/0" do
    test "returns the approved top-level sections" do
      assert ["Dashboard", "Content", "Service"] =
               AdminMenu.sections() |> Enum.map(& &1.title)
    end

    test "does not expose the removed PKI module" do
      refute Enum.any?(AdminMenu.sections(), fn section ->
               Enum.any?(section.groups, &(&1.id == "pki"))
             end)

      assert_raise ArgumentError, fn -> AdminMenu.find_group!("pki") end
      assert AdminMenu.active_id(nil, "/pki/ca") == nil
    end

    test "does not expose disabled Caddy management" do
      refute Enum.any?(AdminMenu.sections(), fn section ->
               Enum.any?(section.groups, &(&1.id == "caddy"))
             end)

      refute Enum.any?(AdminMenu.enabled_items(), &String.starts_with?(&1.path, "/caddy"))
      assert AdminMenu.active_id(nil, "/caddy") == nil
      assert AdminMenu.active_id(nil, "/caddy/config") == nil
    end

    test "does not expose removed legacy platform and mnesia modules" do
      refute Enum.any?(AdminMenu.enabled_items(), &(&1.id == "command_platform_legacy"))
      refute Enum.any?(AdminMenu.enabled_items(), &(&1.id == "mnesia"))

      assert_raise ArgumentError, fn -> AdminMenu.find_item!("command_platform_legacy") end
      assert_raise ArgumentError, fn -> AdminMenu.find_item!("mnesia") end

      assert AdminMenu.active_id(nil, "/command_platform") == nil
      assert AdminMenu.active_id(nil, "/mnesia") == nil
    end

    test "opens Gao Knowledge and retains access to legacy notes under content" do
      content = Enum.find(AdminMenu.sections(), &(&1.id == "content"))

      assert %{id: "gao_knowledge", title: "Gao Knowledge", items: [browser]} =
               Enum.find(content.groups, &(&1.id == "gao_knowledge"))

      assert %{id: "gao_knowledge_files", label: "Files", path: "/gao_knowledge"} = browser
      assert AdminMenu.active_id(nil, "/gao_knowledge") == "gao_knowledge_files"

      assert %{id: "gao_notes", title: "Legacy notes"} =
               gao_notes =
               Enum.find(content.groups, &(&1.id == "gao_notes"))

      assert [
               %{
                 id: "gao_note_dashboard",
                 label: "Dashboard",
                 path: "/gao_notes",
                 exact: true
               },
               %{id: "gao_note_list", label: "Note List", path: "/gao_notes/notes"},
               %{
                 id: "gao_note_label_settings",
                 label: "Label Settings",
                 path: "/gao_notes/label_settings"
               },
               %{
                 id: "gao_note_recycle_bin",
                 label: "Recycle Bin",
                 path: "/gao_notes/recycle_bin"
               },
               %{id: "gao_note_logs", label: "Log", path: "/gao_notes/logs"},
               %{id: "gao_note_mcp", label: "MCP", path: "/gao_notes/mcp"},
               %{id: "gao_note_settings", label: "Settings", path: "/gao_notes/settings"}
             ] = gao_notes.items

      refute Enum.any?(
               gao_notes.items,
               &(&1.label in ["Note Attachments", "Note References", "Note Assets"])
             )
    end

    test "includes Scout under the service section" do
      service = Enum.find(AdminMenu.sections(), &(&1.id == "service"))

      assert %{id: "scout", title: "Scout"} =
               scout =
               Enum.find(service.groups, &(&1.id == "scout"))

      assert [
               %{id: "scout_dashboard", label: "Scout Dashboard", path: "/scout"}
             ] = scout.items
    end

    test "includes Proxy Rules under the service section" do
      service = Enum.find(AdminMenu.sections(), &(&1.id == "service"))

      assert %{id: "proxy_rules", title: "Proxy Rules"} =
               group = Enum.find(service.groups, &(&1.id == "proxy_rules"))

      assert [%{id: "proxy_rules_dashboard", label: "Dashboard", path: "/proxy-rules"}] =
               group.items
    end
  end

  describe "removed AWS management" do
    test "does not expose AWS or Lightsail navigation" do
      refute Enum.any?(AdminMenu.sections(), &(&1.id == "cloud"))
      assert_raise ArgumentError, fn -> AdminMenu.find_group!("aws") end
      assert_raise ArgumentError, fn -> AdminMenu.find_item!("lightsail_instance") end
      refute Enum.any?(AdminMenu.enabled_items(), &String.starts_with?(&1.path, "/aws"))
      assert AdminMenu.active_id(nil, "/aws/dynamo_db") == nil

      for id <- [
            "storage_files",
            "storage_config",
            "gao_note_list",
            "scout_dashboard",
            "commander_list"
          ] do
        assert %{id: ^id} = AdminMenu.find_item!(id)
      end
    end
  end

  describe "active branch matching" do
    test "opens only the group containing the active item" do
      assert AdminMenu.group_open?(AdminMenu.find_group!("storage"), "storage_files")
      refute AdminMenu.group_open?(AdminMenu.find_group!("blogs"), "storage_files")
    end

    test "prefers explicit active menu and falls back to path matching" do
      assert AdminMenu.active_id(nil, "/blogs/import") == "blog_import"
      assert AdminMenu.active_id("storage_files", "/blogs/import") == "storage_files"
    end

    test "matches GaoNote routes to their content menu items" do
      assert AdminMenu.active_id(nil, "/gao_notes") == "gao_note_dashboard"
      assert AdminMenu.active_id(nil, "/gao_notes/notes") == "gao_note_list"
      assert AdminMenu.active_id(nil, "/gao_notes/notes/new") == "gao_note_list"
      assert AdminMenu.active_id(nil, "/gao_notes/label_settings") == "gao_note_label_settings"
      assert AdminMenu.active_id(nil, "/gao_notes/attachments") == nil

      assert AdminMenu.active_id(nil, "/gao_notes/notes/note-id/attachments/file.txt") ==
               "gao_note_list"

      assert AdminMenu.active_id(nil, "/gao_notes/recycle_bin") == "gao_note_recycle_bin"
      assert AdminMenu.active_id(nil, "/gao_notes/logs") == "gao_note_logs"
      assert AdminMenu.active_id(nil, "/gao_notes/mcp") == "gao_note_mcp"
      assert AdminMenu.active_id(nil, "/gao_notes/references") == nil
      assert AdminMenu.active_id(nil, "/gao_notes/assets") == nil
      assert AdminMenu.group_open?(AdminMenu.find_group!("gao_notes"), "gao_note_list")
      assert AdminMenu.group_open?(AdminMenu.find_group!("gao_notes"), "gao_note_dashboard")
    end

    test "matches Scout routes to the service menu item" do
      assert AdminMenu.active_id(nil, "/scout") == "scout_dashboard"
      assert AdminMenu.active_id(nil, "/scout/jobs") == "scout_dashboard"
      assert AdminMenu.group_open?(AdminMenu.find_group!("scout"), "scout_dashboard")
    end

    test "matches Proxy Rules routes to the service menu item" do
      assert AdminMenu.active_id(nil, "/proxy-rules") == "proxy_rules_dashboard"
      assert AdminMenu.group_open?(AdminMenu.find_group!("proxy_rules"), "proxy_rules_dashboard")
    end
  end

  describe "router" do
    test "exposes the Proxy Rules dashboard route" do
      paths = GSMLG.AdminWeb.Router |> Phoenix.Router.routes() |> Enum.map(& &1.path)
      assert "/proxy-rules" in paths
    end

    test "exposes note editor routes and the authenticated raw attachment route only" do
      routes = GSMLG.AdminWeb.Router |> Phoenix.Router.routes()
      gao_note_routes = Enum.filter(routes, &String.starts_with?(&1.path, "/gao_notes"))
      paths = Enum.map(gao_note_routes, & &1.path)

      assert "/gao_notes/notes/:note_id/attachments/*path" in paths
      assert "/gao_notes" in paths
      assert "/gao_notes/notes" in paths
      assert "/gao_notes/notes/new" in paths
      assert "/gao_notes/notes/:id/edit" in paths
      refute "/gao_notes/notes/:id/attachments" in paths
      refute "/gao_notes/attachments" in paths
      refute Enum.any?(paths, &String.contains?(&1, "/references"))
      refute Enum.any?(paths, &String.contains?(&1, "/assets"))
    end

    test "does not expose PKI routes" do
      paths = GSMLG.AdminWeb.Router |> Phoenix.Router.routes() |> Enum.map(& &1.path)

      refute Enum.any?(paths, &String.starts_with?(&1, "/pki"))
    end

    test "does not expose legacy platform or mnesia routes" do
      paths = GSMLG.AdminWeb.Router |> Phoenix.Router.routes() |> Enum.map(& &1.path)

      refute "/command_platform" in paths
      refute "/pty_terminal/:agent_id" in paths
      refute "/mnesia" in paths
    end
  end
end
