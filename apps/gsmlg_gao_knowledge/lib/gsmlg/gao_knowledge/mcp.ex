defmodule GSMLG.GaoKnowledge.MCP do
  @moduledoc false

  alias Backplane.McpProtocol.Server.Response
  alias GSMLG.GaoKnowledge

  def execute(fun, params, %{assigns: %{actor: %{id: _} = actor}} = frame) do
    params = stringify(params)

    case fun.(actor, params) do
      {:ok, data} -> {:reply, Response.structured(Response.tool(), data), frame}
      {:error, reason} -> tool_error(reason, frame)
    end
  end

  def execute(_fun, _params, frame), do: tool_error(:forbidden, frame)

  defp tool_error(reason, frame) do
    data =
      case reason do
        {:operation_pending, id} -> %{code: "operation_pending", operation_id: id}
        atom when is_atom(atom) -> %{code: Atom.to_string(atom)}
        _ -> %{code: "storage_unavailable"}
      end

    result = Response.tool() |> Response.structured(data) |> Map.put(:isError, true)
    {:reply, result, frame}
  end

  defp stringify(values) when is_list(values), do: Enum.map(values, &stringify/1)

  defp stringify(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(value), do: value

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
    def call(conn, opts), do: StreamableHTTP.Plug.call(conn, opts)
  end
end
