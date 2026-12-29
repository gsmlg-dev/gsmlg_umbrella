defmodule GSMLG.AdminWeb.Components.AdminNavigationTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias GSMLG.AdminWeb.Components.AdminNavigation

  describe "local_app_bar/1" do
    test "omits the quick-page menu when no navigation slot is supplied" do
      html = render_component(&GSMLG.Component.Admin.local_app_bar/1, page_title: "Home")
      document = Floki.parse_fragment!(html)

      assert Floki.find(document, "#admin-app-menu") == []
      assert Floki.find(document, "#admin-app-menu-popover") == []
      assert Floki.find(document, ~s(button[commandfor="admin-app-menu-popover"])) == []
      assert Floki.find(document, ~s(a[href="/users"])) == []
      assert Floki.find(document, ~s(a[href="/commander/list"])) == []
      assert Floki.find(document, ~s(a[href="/caddy"])) == []
    end

    test "the link home has a labeled inline GSMLG.DEV logo" do
      html = render_component(&GSMLG.Component.Admin.local_app_bar/1, page_title: "Home")
      document = Floki.parse_fragment!(html)
      assert [logo] = Floki.find(document, "a[href='/'] svg[data-icon='brand:gsmlg-dev-lockup']")
      assert Floki.attribute(logo, "role") == ["img"]
      assert Floki.attribute(logo, "aria-label") == ["GSMLG.DEV"]
      assert Floki.attribute(logo, "data-icon-variant") == ["mono"]

      assert Floki.find(document, "logo-gsmlg-dev, [data-icon-missing], [data-icon-provider]") ==
               []
    end

    test "keeps theme and sign-out controls without an appbar menu" do
      html = render_component(&GSMLG.Component.Admin.local_app_bar/1, page_title: "Home")
      document = Floki.parse_fragment!(html)

      assert Floki.find(document, ~s(button[aria-label="Toggle mobile menu"])) == []
      assert Floki.find(document, "#appbar-mobile-menu") == []
      assert [_theme_switcher] = Floki.find(document, ~s([phx-hook="ThemeSwitcher"]))

      assert [sign_out] =
               Floki.find(document, ~s(a[href="/sign_out"][data-admin-sign-out="true"]))

      assert Floki.text(sign_out) =~ "Sign Out"
    end
  end

  describe "left_menu/1" do
    test "provides a persistent collapse control and named icon links" do
      html = render_component(&AdminNavigation.left_menu/1, active_menu: "gao_knowledge_files")
      document = Floki.parse_fragment!(html)

      # HTML parsers silently collapse duplicate attributes, so check the raw SVG tags.
      for [tag] <- Regex.scan(~r/<svg\b[^>]*>/, html) do
        assert length(Regex.scan(~r/\saria-hidden=/, tag)) == 1
      end

      assert [navigation] =
               Floki.find(document, ~s(#admin-sidebar[phx-hook="DuskmoonLeftMenu"]))

      assert Floki.attribute(navigation, "data-storage-key") == ["gsmlg:admin-sidebar-collapsed"]

      assert [_toggle] =
               Floki.find(
                 navigation,
                 ~s(button[data-left-menu-toggle][aria-controls="admin-sidebar-scroll"][aria-expanded="true"])
               )

      brands = %{
        "admin_home" => "brand:gsmlg-umbrella-admin-web",
        "gao_knowledge_files" => "brand:gsmlg-umbrella-gao-knowledge",
        "commander_list" => "brand:gsmlg-umbrella-commander",
        "browser_dashboard" => "brand:gsmlg-umbrella-browser",
        "browser_nodes" => "brand:gsmlg-umbrella-browser-agent",
        "scout_dashboard" => "brand:gsmlg-umbrella-scout-server"
      }

      for item <- GSMLG.AdminWeb.AdminMenu.enabled_items() do
        assert [link] = Floki.find(navigation, ~s(a[href="#{item.path}"]))
        assert Floki.attribute(link, "aria-label") == [item.label]
        assert [icon] = Floki.find(link, "svg")
        assert [id] = Floki.attribute(icon, "data-icon")
        assert id == item.icon

        if brand = brands[item.id] do
          assert id == brand
        else
          assert "ui:" <> _ = id
        end

        assert Floki.attribute(icon, "aria-hidden") == ["true"]
        assert [_label] = Floki.find(link, "[data-left-menu-label]")
        assert [_hint] = Floki.attribute(link, "data-left-menu-tooltip")
      end

      assert Floki.find(navigation, "[data-icon-missing], [data-icon-provider]") == []
    end

    test "renders the active branch and current page state" do
      html = render_component(&AdminNavigation.left_menu/1, active_menu: "storage_files")

      assert html =~ ~s(aria-label="Admin navigation")
      assert html =~ "Storage"
      assert html =~ "File Browser"
      assert html =~ ~s(data-menu-group="storage")
      assert html =~ ~r/<details(?=[^>]*data-menu-group="storage")(?=[^>]*open)/
      refute html =~ ~r/<details(?=[^>]*data-menu-group="blogs")(?=[^>]*open)/
      assert html =~ ~s(aria-current="page")
    end

    test "does not render disabled Caddy management" do
      html = render_component(&AdminNavigation.left_menu/1, active_menu: nil)
      document = Floki.parse_fragment!(html)

      refute html =~ "Caddy"
      assert Floki.find(document, ~s([data-menu-group="caddy"])) == []
      assert Floki.find(document, ~s(a[href^="/caddy"])) == []
    end

    test "does not render the removed PKI module" do
      html = render_component(&AdminNavigation.left_menu/1, active_menu: nil)

      refute html =~ "PKI"
      refute html =~ ~s(data-menu-group="pki")
      refute html =~ ~s(href="/pki/ca")
      refute html =~ ~s(href="/pki/certificates")
      refute html =~ ~s(href="/pki/csr")
      refute html =~ ~s(href="/pki/search")
      refute html =~ ~s(href="/pki/analytics")
    end

    test "does not render removed AWS management" do
      html = render_component(&AdminNavigation.left_menu/1, active_menu: "storage_files")
      document = Floki.parse_fragment!(html)

      refute html =~ "AWS"
      refute html =~ "Lightsail"
      assert Floki.find(document, ~s([data-menu-group="aws"])) == []
      assert Floki.find(document, ~s(a[href^="/aws"])) == []
      assert [_storage] = Floki.find(document, ~s(a[href="/storage"][aria-current="page"]))
    end

    test "renders Gao Knowledge without legacy note links" do
      html = render_component(&AdminNavigation.left_menu/1, active_menu: "gao_knowledge_files")
      document = Floki.parse_fragment!(html)

      assert html =~ "Content"
      assert html =~ "Gao Knowledge"

      assert [_knowledge] =
               Floki.find(document, ~s(a[href="/gao_knowledge"][aria-current="page"]))

      assert html =~ ~r/<details(?=[^>]*data-menu-group="gao_knowledge")(?=[^>]*open)/
      refute html =~ "Legacy notes"
      assert Floki.find(document, ~s([data-menu-group="gao_notes"])) == []
      assert Floki.find(document, ~s(a[href^="/gao_notes"])) == []
    end

    test "a retired active menu cannot restore legacy note navigation" do
      html = render_component(&AdminNavigation.left_menu/1, active_menu: "gao_note_list")
      document = Floki.parse_fragment!(html)

      assert Floki.find(document, ~s(a[href^="/gao_notes"])) == []
      assert Floki.find(document, ~s([aria-current="page"])) == []
    end

    test "renders Scout as the active service branch" do
      html =
        render_component(&AdminNavigation.left_menu/1,
          active_menu: "scout_dashboard"
        )

      assert html =~ "Scout Dashboard"
      assert html =~ ~s(href="/scout")
      assert html =~ ~r/<details(?=[^>]*data-menu-group="scout")(?=[^>]*open)/
      assert html =~ ~s(aria-current="page")
    end
  end

  describe "Layouts.app/1" do
    test "keeps mobile navigation expanded with separate component ids" do
      html =
        render_component(&GSMLG.AdminWeb.Layouts.app/1,
          flash: %{},
          active_menu: "gao_knowledge_files",
          inner_block: [
            %{
              __slot__: :inner_block,
              inner_block: fn _, _ -> "PAGE BODY" end
            }
          ]
        )

      document = Floki.parse_fragment!(html)
      assert [desktop] = Floki.find(document, "#admin-sidebar")
      assert [bootstrap] = Floki.find(document, "script[data-sidebar-key]")

      assert Floki.attribute(bootstrap, "data-sidebar-key") ==
               Floki.attribute(desktop, "data-storage-key")

      assert [_desktop] = Floki.find(document, "script[data-sidebar-key] + #admin-sidebar")
      assert [_toggle] = Floki.find(desktop, "[data-left-menu-toggle]")
      assert [mobile] = Floki.find(document, "#admin-mobile-menu")
      assert Floki.find(mobile, "[data-left-menu-toggle]") == []
      assert Floki.attribute(mobile, "data-storage-key") == []

      for navigation <- [desktop, mobile] do
        assert [_knowledge] =
                 Floki.find(navigation, ~s(a[href="/gao_knowledge"][aria-current="page"]))

        assert Floki.find(navigation, ~s([data-menu-group="gao_notes"])) == []
        assert Floki.find(navigation, ~s(a[href^="/gao_notes"])) == []
      end

      ids = Floki.find(document, "[id]") |> Enum.flat_map(&Floki.attribute(&1, "id"))
      assert Enum.uniq(ids) == ids
    end

    test "keeps Storage navigation available in the appbar menu" do
      html =
        render_component(&GSMLG.AdminWeb.Layouts.app/1,
          flash: %{},
          page_title: "Storage",
          active_menu: "storage_files",
          inner_block: [
            %{
              __slot__: :inner_block,
              inner_block: fn _, _ -> "PAGE BODY" end
            }
          ]
        )

      document = Floki.parse_fragment!(html)
      assert [popover] = Floki.find(document, "#admin-app-menu-popover")
      assert [_files] = Floki.find(popover, ~s(a[href="/storage"][aria-current="page"]))
      assert [_config] = Floki.find(popover, ~s(a[href="/storage/config"]))
    end

    test "renders the global navigation and page body" do
      html =
        render_component(&GSMLG.AdminWeb.Layouts.app/1,
          flash: %{},
          page_title: "Users",
          active_menu: "user_list",
          inner_block: [
            %{
              __slot__: :inner_block,
              inner_block: fn _, _ -> "PAGE BODY" end
            }
          ]
        )

      assert html =~ "PAGE BODY"
      assert html =~ ~s(aria-label="Admin navigation")
      assert html =~ ~r/<details(?=[^>]*data-menu-group="users")(?=[^>]*open)/
    end
  end
end
