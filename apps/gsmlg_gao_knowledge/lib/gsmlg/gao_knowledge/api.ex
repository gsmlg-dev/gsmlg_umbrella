defmodule GSMLG.GaoKnowledge.API do
  @moduledoc "The common parameter names and public error codes for MCP and GraphQL."

  def params(values) when is_list(values), do: Enum.map(values, &params/1)

  def params(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {to_string(k), params(v)} end)

  def params(value), do: value

  def error({:operation_pending, id}), do: %{code: "operation_pending", operation_id: id}
  def error(reason) when is_atom(reason), do: %{code: Atom.to_string(reason)}
  def error(_reason), do: %{code: "storage_unavailable"}
end
