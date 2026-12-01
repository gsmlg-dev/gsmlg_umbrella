defmodule GSMLG.GaoKnowledge.Okf.Projection do
  @moduledoc false

  def text(nil), do: {nil, []}

  def text(body) do
    if safe_string?(body) do
      {body, []}
    else
      {nil, [diagnostic(["body"], "PostgreSQL text cannot represent NUL bytes")]}
    end
  end

  def jsonb(nil), do: {nil, []}

  def jsonb(frontmatter) do
    {:ok, projection, diagnostics} = value(frontmatter, [])
    {projection, diagnostics}
  end

  def diagnostic_text(value) when is_binary(value) do
    if safe_string?(value), do: value, else: inspect(value)
  end

  def diagnostic_text(value), do: value

  defp value(map, path) when is_map(map) do
    {projected, diagnostics} =
      map
      |> Enum.sort()
      |> Enum.reduce({%{}, []}, fn {key, item}, {acc, diagnostics} ->
        next = [key | path]

        if is_binary(key) and safe_string?(key) do
          case value(item, next) do
            {:ok, value, errors} -> {Map.put(acc, key, value), [errors | diagnostics]}
            {:error, errors} -> {acc, [errors | diagnostics]}
          end
        else
          {acc,
           [
             [diagnostic(next, "JSONB mapping keys must be UTF-8 strings without NUL bytes")]
             | diagnostics
           ]}
        end
      end)

    {:ok, projected, diagnostics |> Enum.reverse() |> List.flatten()}
  end

  defp value(items, path) when is_list(items) do
    results =
      items |> Enum.with_index() |> Enum.map(fn {item, index} -> value(item, [index | path]) end)

    if Enum.all?(results, &match?({:ok, _, _}, &1)) do
      {:ok, Enum.map(results, &elem(&1, 1)), Enum.flat_map(results, &elem(&1, 2))}
    else
      {:error, Enum.flat_map(results, fn result -> elem(result, tuple_size(result) - 1) end)}
    end
  end

  defp value(value, path) when is_binary(value) do
    if safe_string?(value) do
      {:ok, value, []}
    else
      {:error, [diagnostic(path, "JSONB cannot represent invalid UTF-8 or NUL bytes")]}
    end
  end

  defp value(value, _) when is_nil(value) or is_boolean(value) or is_number(value),
    do: {:ok, value, []}

  defp value(_, path),
    do: {:error, [diagnostic(path, "YAML scalar cannot be represented in JSONB")]}

  defp safe_string?(value), do: String.valid?(value) and :binary.match(value, <<0>>) == :nomatch

  defp diagnostic(path, message) do
    %{
      code: :unprojectable_value,
      field: path |> Enum.reverse() |> Enum.map(&diagnostic_text/1),
      message: message
    }
  end
end
