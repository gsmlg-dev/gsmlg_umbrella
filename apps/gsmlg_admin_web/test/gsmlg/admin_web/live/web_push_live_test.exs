defmodule GSMLG.AdminWeb.WebPushLiveTest do
  use GSMLG.AdminWeb.ConnCase

  import GSMLG.AccountsFixtures
  import Phoenix.LiveViewTest

  alias GSMLG.AdminWeb.Guardian, as: AdminGuardian
  alias GSMLG.WebPush.Subscriptions

  test "subscription popovers keep their targets when the grid connects", %{conn: conn} do
    endpoint = "https://example.test/subscriptions/grid-#{System.unique_integer([:positive])}"
    Subscriptions.create(%{endpoint: endpoint, keys: %{auth: "test-auth", p256dh: "test-key"}})
    on_exit(fn -> Subscriptions.remove(endpoint) end)

    conn =
      conn
      |> Plug.Test.init_test_session(%{})
      |> Guardian.Plug.sign_in(AdminGuardian, user_fixture(), %{}, token_type: "access")
      |> get(~p"/web_push")

    targets =
      conn
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query(
        ~s|#web-push-subscriptions tr:has(input[value="#{endpoint}"]) button[command="toggle-popover"]|
      )
      |> LazyHTML.attribute("commandfor")

    assert [endpoint_id, key_id] = targets
    refute endpoint_id == key_id

    {:ok, view, _html} = live(conn)

    for id <- targets do
      assert has_element?(view, ~s(#web-push-subscriptions button[commandfor="#{id}"]))
      assert has_element?(view, "##{id}[popover]")
    end
  end
end
