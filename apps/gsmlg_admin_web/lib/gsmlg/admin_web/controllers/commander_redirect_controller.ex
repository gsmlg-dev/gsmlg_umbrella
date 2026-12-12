defmodule GSMLG.AdminWeb.CommanderRedirectController do
  use GSMLG.AdminWeb, :controller

  def index(conn, _params) do
    redirect(conn, to: ~p"/commander/list")
  end
end
