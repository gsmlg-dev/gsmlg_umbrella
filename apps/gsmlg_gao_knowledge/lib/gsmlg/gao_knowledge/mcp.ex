defmodule GSMLG.GaoKnowledge.MCP do
  @moduledoc false

  alias Backplane.McpProtocol.Server.Response
  alias GSMLG.GaoKnowledge
  alias GSMLG.GaoKnowledge.API

  def execute(fun, params, %{assigns: %{actor: %{id: _} = actor}} = frame) do
    case fun.(actor, API.params(params)) do
      {:ok, data} -> {:reply, Response.structured(Response.tool(), data), frame}
      {:error, reason} -> tool_error(reason, frame)
    end
  end

  def execute(_fun, _params, frame), do: tool_error(:forbidden, frame)

  defp tool_error(reason, frame) do
    result = Response.tool() |> Response.structured(API.error(reason)) |> Map.put(:isError, true)
    {:reply, result, frame}
  end

  defmodule Read do
    @moduledoc "Read an exact text range of an existing knowledge file."
    use Backplane.McpProtocol.Server.Component, type: :tool

    schema do
      %{
        bundle: {:required, :string},
        path: {:required, :string},
        revision: :string,
        start_line: :integer,
        line_count: :integer,
        max_bytes: :integer,
        cursor: :string
      }
    end

    @impl true
    def execute(params, frame),
      do: GSMLG.GaoKnowledge.MCP.execute(&GaoKnowledge.read/2, params, frame)

    @impl true
    def annotations, do: %{readOnlyHint: true, destructiveHint: false, idempotentHint: true}
  end

  defmodule Edit do
    @moduledoc "Replace exact, unique spans in an existing text file at its expected revision."
    use Backplane.McpProtocol.Server.Component, type: :tool

    schema do
      %{
        bundle: {:required, :string},
        path: {:required, :string},
        expected_revision: {:required, :string},
        request_id: {:required, :string},
        edits:
          {:required, {:list, %{old_text: {:required, :string}, new_text: {:required, :string}}}}
      }
    end

    @impl true
    def execute(params, frame),
      do: GSMLG.GaoKnowledge.MCP.execute(&GaoKnowledge.edit/2, params, frame)

    @impl true
    def annotations, do: %{readOnlyHint: false, destructiveHint: true, idempotentHint: true}
  end

  defmodule Server do
    @moduledoc false

    use Backplane.McpProtocol.Server,
      name: "gsmlg-gao-knowledge",
      version: "1.0.0",
      capabilities: [:tools]

    component(GSMLG.GaoKnowledge.MCP.Read, name: "knowledge.read")
    component(GSMLG.GaoKnowledge.MCP.Edit, name: "knowledge.edit")
  end

  defmodule Plug do
    @moduledoc false

    @behaviour Elixir.Plug

    alias Backplane.McpProtocol.Server.Transport.StreamableHTTP

    @impl true
    def init(opts), do: StreamableHTTP.Plug.init(Keyword.put(opts, :server, Server))

    @impl true
    def call(conn, opts) do
      allowed = Map.get(conn.private, :mcp_allowed_origins, opts.allowed_origins)
      StreamableHTTP.Plug.call(conn, %{opts | allowed_origins: allowed})
    end
  end
end
