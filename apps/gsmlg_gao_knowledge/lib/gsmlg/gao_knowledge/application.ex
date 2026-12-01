defmodule GSMLG.GaoKnowledge.Application do
  @moduledoc false
  use Application

  alias GSMLG.GaoKnowledge.{Bundle, Reconciler}

  @impl true
  def start(_type, _args) do
    storage =
      case Bundle.settings() do
        %{enabled: true} = settings ->
          [{GSMLG.Storage.EmbeddedESS.Host, settings}, Reconciler]

        _ ->
          []
      end

    children = [
      {GSMLG.GaoKnowledge.MCP.Server, transport: {:streamable_http, start: true}} | storage
    ]

    Supervisor.start_link(children, strategy: :rest_for_one, name: GSMLG.GaoKnowledge.Supervisor)
  end
end
