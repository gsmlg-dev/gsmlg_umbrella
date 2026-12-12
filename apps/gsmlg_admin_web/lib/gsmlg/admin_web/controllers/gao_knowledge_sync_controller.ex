defmodule GSMLG.AdminWeb.GaoKnowledgeSyncController do
  use GSMLG.AdminWeb, :controller

  alias GSMLG.AdminWeb.Guardian
  alias GSMLG.GaoKnowledge.Sync

  @error_statuses %{
    "invalid_path" => 400,
    "invalid_input" => 400,
    "invalid_cursor" => 400,
    "unauthorized" => 401,
    "forbidden" => 403,
    "not_found" => 404,
    "scope_changed" => 409,
    "revision_conflict" => 409,
    "idempotency_conflict" => 409,
    "namespace_conflict" => 409,
    "staging_mismatch" => 409,
    "cursor_expired" => 410,
    "version_unavailable" => 410,
    "operation_pending" => 202,
    "sync_not_ready" => 503,
    "unavailable" => 503
  }

  plug(GSMLG.AdminWeb.Plugs.VerifyMCPOrigin)
  plug(:authorize_bundle)

  for action <- [:baseline, :changes, :download, :stage, :commit, :receipt] do
    def unquote(action)(conn, params) do
      conn.assigns.actor
      |> Sync.request(conn.path_params["bundle"], unquote(action), Map.delete(params, "bundle"))
      |> respond(conn)
    end
  end

  defp authorize_bundle(conn, _opts) do
    claims = Guardian.Plug.current_claims(conn)

    if allowed_bundle?(claims, conn.path_params["bundle"]) do
      conn
    else
      conn |> error("forbidden") |> halt()
    end
  end

  defp allowed_bundle?(%{"gao_knowledge_bundles" => bundles}, bundle) when is_list(bundles) do
    Enum.all?(bundles, &(is_binary(&1) and byte_size(&1) > 0)) and bundle in bundles
  end

  defp allowed_bundle?(_claims, _bundle), do: false

  defp respond({:ok, %{"error" => code} = result}, conn) do
    case Map.fetch(@error_statuses, code) do
      {:ok, status} -> conn |> put_status(status) |> json(result)
      :error -> error(conn, "unavailable")
    end
  end

  defp respond({:ok, result}, conn) when is_map(result), do: json(conn, result)

  defp respond({:error, reason}, conn) when is_atom(reason),
    do: error(conn, Atom.to_string(reason))

  defp respond(_result, conn), do: error(conn, "unavailable")

  defp error(conn, code) do
    case Map.fetch(@error_statuses, code) do
      {:ok, status} -> conn |> put_status(status) |> json(%{error: code})
      :error -> conn |> put_status(503) |> json(%{error: "unavailable"})
    end
  end
end
