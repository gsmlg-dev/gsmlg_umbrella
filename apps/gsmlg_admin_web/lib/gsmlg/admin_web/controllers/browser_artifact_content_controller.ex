defmodule GSMLG.AdminWeb.BrowserArtifactContentController do
  use GSMLG.AdminWeb, :controller

  alias GSMLG.AdminWeb.BrowserAPI.ArtifactDownload

  def show(conn, %{"id" => artifact_id}) do
    ArtifactDownload.send(conn, Guardian.Plug.current_resource(conn), artifact_id, :web)
  end
end
