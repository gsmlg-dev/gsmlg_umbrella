defmodule GSMLG.AdminWeb.NodeControllerTest do
  use GSMLG.AdminWeb.ConnCase, async: false

  import GSMLG.AccountsFixtures

  setup %{conn: conn} do
    previous =
      for key <- [:node_identity_locked, :node_lifecycle_locked], into: %{} do
        {key, Application.fetch_env(:gsmlg, key)}
      end

    Application.put_env(:gsmlg, :node_identity_locked, false)
    Application.put_env(:gsmlg, :node_lifecycle_locked, false)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, original} -> Application.put_env(:gsmlg, key, original)
          :error -> Application.delete_env(:gsmlg, key)
        end
      end
    end)

    conn =
      conn
      |> Plug.Test.init_test_session(%{})
      |> Guardian.Plug.sign_in(GSMLG.AdminWeb.Guardian, user_fixture(), %{}, token_type: "access")

    %{conn: conn}
  end

  test "standalone identity explains read-only controls and disables mutations", %{conn: conn} do
    Application.put_env(:gsmlg, :node_identity_locked, true)
    page = conn |> get(~p"/node_management") |> html_response(200) |> Floki.parse_document!()

    assert Floki.text(Floki.find(page, "#node-identity-lock")) =~ "standalone"
    assert Floki.text(Floki.find(page, "#node-identity-lock")) =~ "read-only"

    for control <- ~w(start stop set-cookie connect configure-cluster) do
      assert [_] = Floki.find(page, ~s([data-node-control="#{control}"][disabled]))
    end
  end

  test "persistent named identity disables lifecycle while retaining peer and cookie controls", %{
    conn: conn
  } do
    Application.put_env(:gsmlg, :node_lifecycle_locked, true)
    page = conn |> get(~p"/node_management") |> html_response(200) |> Floki.parse_document!()

    assert Floki.text(Floki.find(page, "#node-identity-lock")) =~ "persistent ESS"

    for control <- ~w(start stop) do
      assert [_] = Floki.find(page, ~s([data-node-control="#{control}"][disabled]))
    end

    for control <- ~w(set-cookie connect configure-cluster) do
      assert [_] = Floki.find(page, ~s|[data-node-control="#{control}"]:not([disabled])|)
    end
  end

  test "standalone direct mutation requests report the lock without changing node state", %{
    conn: conn
  } do
    Application.put_env(:gsmlg, :node_identity_locked, true)
    identity = {Node.self(), Node.alive?(), Node.get_cookie()}
    cluster = GSMLG.Cluster.config()

    for params <- [
          %{"action" => "start-node"},
          %{"action" => "stop-node"},
          %{"action" => "set-node-cookie", "cookie" => ""},
          %{"action" => "set-node-cookie", "cookie" => "locked-node-test-cookie"},
          %{"action" => "connect-node", "target_node" => ""},
          %{"action" => "disconnect-node", "target_node" => ""},
          %{"action" => "configure-cluster", "enabled" => "true"}
        ] do
      response = post(conn, ~p"/node_management", params)
      assert redirected_to(response) == ~p"/node_management"
      assert Phoenix.Flash.get(response.assigns.flash, :error) =~ "standalone"
      assert {Node.self(), Node.alive?(), Node.get_cookie()} == identity
      assert GSMLG.Cluster.config() == cluster
    end
  end

  test "named persistent lifecycle requests return normal lock feedback", %{conn: conn} do
    Application.put_env(:gsmlg, :node_lifecycle_locked, true)

    for action <- ["start-node", "stop-node"] do
      response = post(conn, ~p"/node_management", %{"action" => action})
      assert redirected_to(response) == ~p"/node_management"
      assert Phoenix.Flash.get(response.assigns.flash, :error) =~ "persistent ESS"
    end
  end

  test "unlocked page keeps controls available and ignored disconnects return feedback", %{
    conn: conn
  } do
    page = conn |> get(~p"/node_management") |> html_response(200) |> Floki.parse_document!()
    assert Floki.find(page, "#node-identity-lock") == []

    for control <- ~w(start stop set-cookie connect configure-cluster) do
      assert [_] = Floki.find(page, ~s|[data-node-control="#{control}"]:not([disabled])|)
    end

    response =
      post(conn, ~p"/node_management", %{
        "action" => "disconnect-node",
        "target_node" => "absent-node@127.0.0.1"
      })

    assert redirected_to(response) == ~p"/node_management"
    assert Phoenix.Flash.get(response.assigns.flash, :error) =~ "Disconnect"
  end
end
