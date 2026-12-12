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

    test "opens Gao Knowledge without exposing legacy notes under content" do
      content = Enum.find(AdminMenu.sections(), &(&1.id == "content"))

      assert %{id: "gao_knowledge", title: "Gao Knowledge", items: [browser]} =
               Enum.find(content.groups, &(&1.id == "gao_knowledge"))

      assert %{id: "gao_knowledge_files", label: "Library", path: "/gao_knowledge"} = browser
      assert AdminMenu.active_id(nil, "/gao_knowledge") == "gao_knowledge_files"
      assert AdminMenu.group_open?(AdminMenu.find_group!("gao_knowledge"), "gao_knowledge_files")

      refute Enum.any?(content.groups, &(&1.id == "gao_notes"))
      refute Enum.any?(AdminMenu.enabled_items(), &String.starts_with?(&1.path, "/gao_notes"))
      assert_raise ArgumentError, fn -> AdminMenu.find_group!("gao_notes") end
      assert_raise ArgumentError, fn -> AdminMenu.find_item!("gao_note_list") end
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
            "gao_knowledge_files",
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

    test "does not match retired note routes to an active menu" do
      for path <- [
            "/gao_notes",
            "/gao_notes/notes",
            "/gao_notes/notes/new",
            "/gao_notes/notes/note-id/attachments/file.txt",
            "/gao_notes/label_settings",
            "/gao_notes/recycle_bin",
            "/gao_notes/logs",
            "/gao_notes/mcp",
            "/gao_notes/settings"
          ] do
        assert AdminMenu.active_id(nil, path) == nil
      end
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

    test "exposes knowledge routes without the retired note interfaces" do
      paths = GSMLG.AdminWeb.Router |> Phoenix.Router.routes() |> Enum.map(& &1.path)

      assert "/gao_knowledge" in paths
      assert "/gao_knowledge/download" in paths
      assert "/mcp/gao_knowledge" in paths

      refute Enum.any?(paths, fn path ->
               String.starts_with?(path, ["/gao_notes", "/api/gao_notes", "/mcp/gao_note"])
             end)
    end

    test "keeps active sockets without the retired note sync transport" do
      paths = Enum.map(GSMLG.AdminWeb.Endpoint.__sockets__(), &elem(&1, 0))

      assert "/socket" in paths
      assert "/live" in paths
      assert "/commander-socket" in paths
      refute "/note-sync" in paths
    end

    test "keeps the Commander shortcut independent from retired notes" do
      assert %{
               plug: GSMLG.AdminWeb.CommanderRedirectController,
               plug_opts: :index
             } =
               Phoenix.Router.route_info(
                 GSMLG.AdminWeb.Router,
                 "GET",
                 "/commander",
                 "localhost"
               )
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
