defmodule GSMLG.Web.PublicNativeHTMLTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias GSMLG.Web.{Layouts, PageHTML, SignHTML}

  test "root has a usable browser color before JavaScript loads" do
    document =
      render_component(&Layouts.root/1, inner_content: "")
      |> native_document()

    assert [theme_color] = Floki.find(document, "meta[name=theme-color]")
    assert [color] = Floki.attribute(theme_color, "content")
    assert color =~ ~r/^#[0-9a-f]{6}$/i
    assert [_root] = Floki.find(document, "html[data-theme=sunshine]")
    assert [_body] = Floki.find(document, "body.bg-surface.text-on-surface")

    assert ["data:image/svg+xml;base64," <> icon] =
             Floki.attribute(document, "link[rel=icon]", "href")

    assert Base.decode64!(icon) =~ ~s(data-icon="brand:gsmlg-umbrella")
  end

  test "an organization without a project mark keeps the neutral DuskMoon group icon" do
    document =
      render_component(&GSMLG.Component.Github.github_owner_icon/1, owner: "zdnsweb")
      |> native_document()

    assert [_group] = Floki.find(document, "svg[data-icon='ui:users'][aria-hidden=true]")
  end

  test "repository groups render native tabs with matching accessible panels" do
    repo = %{
      "name" => "native-ui",
      "full_name" => "gsmlg-dev/native-ui",
      "owner" => %{"login" => "gsmlg-dev"},
      "stargazers_count" => 1,
      "description" => "A repository card",
      "updated_at" => "2026-11-21T00:00:00Z",
      "has_pages" => false,
      "language" => "Elixir"
    }

    groups = [{"gsmlg-dev", [repo]}, {"gsmlg-opt", []}, {"gsmlg-app", []}]

    document =
      render_component(&PageHTML.index/1,
        flash: %{},
        group_repos: groups,
        active_repo_group: "gsmlg-dev"
      )
      |> native_document()

    assert [first, second, third] = Floki.find(document, "button[role=tab]")
    assert Floki.attribute(first, "aria-selected") == ["true"]
    assert Floki.attribute(second, "aria-selected") == ["false"]
    assert Floki.attribute(third, "aria-selected") == ["false"]
    assert [visible] = Floki.find(document, "section[role=tabpanel]:not([hidden])")
    assert Floki.attribute(visible, "aria-labelledby") == Floki.attribute(first, "id")
    assert [_card] = Floki.find(visible, "article")
    assert [_link] = Floki.find(visible, "a[href='https://github.com/gsmlg-dev/native-ui']")

    assert [_star] =
             Floki.find(
               visible,
               "a[href$='/stargazers'] svg[data-icon='ui:star'][data-icon-variant=solid][role=img]"
             )

    profiles = Floki.find(document, "header a[href='https://github.com/gsmlg-dev']")
    assert profiles != []

    home_links = Floki.find(document, "header a[href='/']")
    assert home_links != []

    for link <- home_links do
      assert Floki.text(link) |> String.trim() != ""
      assert [_icon] = Floki.find(link, "svg[data-icon='brand:gsmlg-umbrella'][aria-hidden=true]")
    end

    for profile <- profiles do
      assert Floki.text(profile) =~ "GitHub"
      assert [_icon] = Floki.find(profile, "svg[data-icon='ui:external-link'][aria-hidden=true]")
    end

    for tab <- [first, second, third] do
      [panel_id] = Floki.attribute(tab, "aria-controls")
      assert [_panel] = Floki.find(document, "section[role=tabpanel]##{panel_id}")
    end
  end

  test "the Umbrella mark is scoped to the project owner and repository" do
    for owner <- ["gsmlg-dev", "another-owner"] do
      repo = %{
        "name" => "gsmlg_umbrella",
        "full_name" => "#{owner}/gsmlg_umbrella",
        "owner" => %{"login" => owner},
        "updated_at" => "2026-12-25T00:00:00Z"
      }

      document =
        render_component(&GSMLG.Component.Github.github_repo_card/1, repo: repo)
        |> native_document()

      assert [link] = Floki.find(document, "a[href='https://github.com/#{repo["full_name"]}']")
      assert String.trim(Floki.text(link)) == "gsmlg_umbrella"
      icons = Floki.find(link, "svg[data-icon='brand:gsmlg-umbrella'][aria-hidden=true]")
      assert length(icons) == if(owner == "gsmlg-dev", do: 1, else: 0)
    end
  end

  test "repository statistics use distinct, labeled original icons" do
    repo = %{
      "name" => "example",
      "html_url" => "https://github.com/gsmlg-dev/example",
      "stargazers_count" => 3,
      "forks" => 2,
      "open_issues" => 1
    }

    document =
      render_component(&GSMLG.Component.Github.github_repo_info_card/1, repo: repo)
      |> native_document()

    for {path, icon} <- [{"stargazers", "star"}, {"forks", "git-fork"}, {"issues", "git-issue"}] do
      assert [_icon] =
               Floki.find(
                 document,
                 "a[href$='/#{path}'] svg[data-icon='ui:#{icon}'][aria-label][role=img]"
               )
    end
  end

  test "legacy authentication buttons stay native without enabling the unwired POST routes" do
    for component <- [&SignHTML.sign_in/1, &SignHTML.sign_up/1] do
      document =
        render_component(component,
          flash: %{},
          changeset: Phoenix.Component.to_form(%{}, as: :auth)
        )
        |> native_document()

      assert [_button] = Floki.find(document, "form#user-form button[type=button]")
      assert Floki.find(document, "form#user-form button[type=submit]") == []
      assert [_password] = Floki.find(document, "form#user-form input[type=password]")
    end
  end

  test "provider links identify each service by name with a decorative sign-in icon" do
    document =
      render_component(&SignHTML.sign_in/1,
        flash: %{},
        changeset: Phoenix.Component.to_form(%{}, as: :auth)
      )
      |> native_document()

    for provider <- ["Google", "Apple"] do
      assert [link] = Enum.filter(Floki.find(document, "a"), &(Floki.text(&1) =~ provider))
      assert [_icon] = Floki.find(link, "svg[data-icon='ui:sign-in'][aria-hidden=true]")
    end
  end

  defp native_document(html) do
    document = Floki.parse_document!(html)

    custom_tags =
      document
      |> Floki.find("*")
      |> Enum.map(&elem(&1, 0))
      |> Enum.filter(&String.contains?(&1, "-"))
      |> Enum.uniq()

    assert custom_tags == []
    assert Floki.find(document, "[data-icon-missing], [data-icon-provider]") == []
    document
  end
end
