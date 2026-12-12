defmodule GSMLG.AdminWeb.GaoKnowledgeSyncControllerTest do
  use GSMLG.AdminWeb.ConnCase, async: false

  import GSMLG.AccountsFixtures

  alias GSMLG.AdminWeb.Guardian

  @actions ~w(baseline changes download stage commit receipt)
  @base "/api/gao_knowledge/sync/v1/library"

  setup do
    settings = Application.fetch_env(:gsmlg_gao_knowledge, :settings)
    Application.put_env(:gsmlg_gao_knowledge, :settings, %{enabled: false})

    on_exit(fn ->
      case settings do
        {:ok, value} -> Application.put_env(:gsmlg_gao_knowledge, :settings, value)
        :error -> Application.delete_env(:gsmlg_gao_knowledge, :settings)
      end
    end)

    :ok
  end

  test "all sync actions require a sync bearer and disable caching", %{conn: conn} do
    for action <- @actions do
      response =
        conn |> put_req_header("accept", "application/json") |> post("#{@base}/#{action}", %{})

      assert json_response(response, 401)["message"] =~ "no_resource"
      assert get_resp_header(response, "cache-control") == ["private, no-store"]
    end
  end

  test "ordinary public and admin access tokens cannot authenticate sync", %{conn: conn} do
    user = user_fixture()

    for module <- [GSMLG.Web.Guardian, Guardian] do
      assert {:ok, bearer, _} = module.encode_and_sign(user, %{}, token_type: "access")

      response =
        conn
        |> put_req_header("authorization", "Bearer " <> bearer)
        |> post("#{@base}/baseline", %{})

      assert json_response(response, 401)
    end
  end

  test "sync tokens without explicit bundle grants are forbidden", %{conn: conn} do
    response = conn |> authenticated_conn(%{}) |> post("#{@base}/baseline", %{})
    assert json_response(response, 403) == %{"error" => "forbidden"}
  end

  test "refresh tokens cannot authenticate sync", %{conn: conn} do
    response = conn |> authenticated_conn(%{}, "refresh") |> post("#{@base}/baseline", %{})

    assert json_response(response, 401)
    assert get_resp_header(response, "cache-control") == ["private, no-store"]
  end

  test "retired API keys cannot authenticate sync", %{conn: conn} do
    for header <- ["x-gaonote-mcp-key", "x-api-key"] do
      response =
        conn |> put_req_header(header, "retired-service-key") |> post("#{@base}/baseline", %{})

      assert json_response(response, 401)["message"] =~ "no_resource"
    end
  end

  test "unavailable sync returns a bounded JSON error without caching", %{conn: conn} do
    ready = authenticated_conn(conn)

    for action <- @actions do
      response = post(ready, "#{@base}/#{action}", %{})

      assert json_response(response, 503) == %{"error" => "unavailable"}
      assert get_resp_header(response, "cache-control") == ["private, no-store"]
      assert get_resp_header(response, "x-content-type-options") == ["nosniff"]
    end
  end

  test "unknown bundles are forbidden", %{conn: conn} do
    Application.put_env(:gsmlg_gao_knowledge, :settings, %{
      enabled: true,
      bundles: [],
      data_root: "/unused-sync-controller-test"
    })

    response = conn |> authenticated_conn() |> post("#{@base}/baseline", %{})
    assert json_response(response, 403) == %{"error" => "forbidden"}
  end

  test "a matching bundle scope permits dispatch", %{conn: conn} do
    response =
      conn
      |> authenticated_conn(%{"gao_knowledge_bundles" => ["library"]})
      |> post("#{@base}/baseline", %{})

    assert json_response(response, 503) == %{"error" => "unavailable"}
  end

  test "bundle scope rejects other bundles, empty scopes and malformed claims", %{conn: conn} do
    user = user_fixture()

    for scope <- [["other"], [], "library", nil, ["library", 123], %{"library" => true}] do
      response =
        conn
        |> authenticated_conn(%{"gao_knowledge_bundles" => scope}, "gao_knowledge_sync", user)
        |> post("#{@base}/baseline", %{})

      assert json_response(response, 403) == %{"error" => "forbidden"}
      assert get_resp_header(response, "cache-control") == ["private, no-store"]
    end
  end

  test "body parameters cannot substitute the route's authorized bundle", %{conn: conn} do
    response =
      conn
      |> authenticated_conn(%{"gao_knowledge_bundles" => ["other"]})
      |> post("#{@base}/baseline", %{bundle: "other"})

    assert json_response(response, 403) == %{"error" => "forbidden"}
  end

  test "browser origins are checked for authenticated sync requests", %{conn: conn} do
    response =
      conn
      |> authenticated_conn()
      |> put_req_header("origin", "https://untrusted.example.test")
      |> post("#{@base}/baseline", %{})

    assert json_response(response, 403) == %{"message" => "Forbidden Origin"}
    assert get_resp_header(response, "cache-control") == ["private, no-store"]
  end

  test "the configured local browser origin can reach sync", %{conn: conn} do
    response =
      conn
      |> authenticated_conn()
      |> put_req_header("origin", "http://localhost:4111")
      |> post("#{@base}/baseline", %{})

    assert json_response(response, 503) == %{"error" => "unavailable"}
  end

  defp authenticated_conn(
         conn,
         claims \\ %{"gao_knowledge_bundles" => ["library"]},
         token_type \\ "gao_knowledge_sync",
         user \\ user_fixture()
       ) do
    assert {:ok, token, _claims} =
             Guardian.encode_and_sign(user, claims, token_type: token_type)

    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end
end
