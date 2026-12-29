defmodule GSMLG.Web.PageControllerTest do
  use GSMLG.Web.ConnCase

  test "GET / renders the English homepage title", %{conn: conn} do
    document =
      conn
      |> get(~p"/?lang=en")
      |> html_response(200)
      |> Floki.parse_document!()

    assert document |> Floki.find("head title") |> Floki.text() |> String.trim() == "Home"
  end

  test "GET / includes a DuskMoon theme on the html root", %{conn: conn} do
    conn = get(conn, "/")
    assert html_response(conn, 200) =~ ~s(<html lang="en" data-theme="sunshine">)
  end

  test "repository tabs pair each account name with its DuskMoon brand", %{conn: conn} do
    document = conn |> get(~p"/") |> html_response(200) |> Floki.parse_document!()

    accounts = %{
      "gsmlg-dev" => "brand:gsmlg-dev",
      "gsmlg-opt" => "brand:gsmlg-opt",
      "gsmlg-app" => "brand:gsmlg-app",
      "gsmlg-ci" => "brand:gsmlg-ci",
      "duskmoon-dev" => "brand:duskmoon",
      "Gao-OS" => "brand:gao-os",
      "gsmlg" => "brand:gsmlg"
    }

    tabs = Floki.find(document, "#home-github-repo-tabs button[role=tab]")

    assert Map.new(tabs, fn tab ->
             [owner | _] = Floki.find(tab, "span")
             assert [icon] = Floki.find(tab, "svg[data-icon-variant=small][aria-hidden=true]")
             [id] = Floki.attribute(icon, "data-icon")
             {Floki.text(owner), id}
           end) == accounts

    assert Floki.find(document, "[data-icon-missing], [data-icon-provider]") == []
  end

  test "GET /not_found", %{conn: conn} do
    conn = get(conn, "/not_found")
    assert html_response(conn, 404) =~ "404"
  end
end
