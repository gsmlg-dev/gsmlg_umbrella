defmodule GSMLG.DialyzerCheck do
  @moduledoc """
  Compare Dialyxir diagnostics by application, source, owning declaration and kind.
  A repeated baseline line accounts for exactly one additional warning.
  """

  @summary ~r/^Total errors: (\d+), Skipped: 0, Unnecessary Skips: 0$/m
  @header ~r/^([^:\n]+\.ex):(\d+)(?::(\d+))?:([a-z][a-z_0-9]*)$/m
  @definitions [:def, :defp, :defmacro, :defmacrop, :defguard, :defguardp, :defdelegate]
  @contracts [:spec, :callback, :macrocallback, :type, :typep, :opaque]

  def compare(warnings, baseline) do
    # List subtraction consumes duplicates individually. Keep locations for the CI report.
    {added, remaining} =
      Enum.reduce(warnings, {[], baseline}, fn {key, location}, {added, remaining} ->
        if key in remaining,
          do: {added, List.delete(remaining, key)},
          else: {[{key, location} | added], remaining}
      end)

    {Enum.reverse(added), remaining}
  end

  def warnings!(output, status, root) do
    output = output |> String.replace(~r/\e\[[0-9;]*m/, "") |> String.replace("\r\n", "\n")
    entries = Regex.scan(@header, output, capture: :all_but_first)
    validate!(output, status, length(entries))

    sources =
      Path.wildcard(Path.join(root, "apps/*/lib/**/*.ex"))
      |> Enum.map(&Path.relative_to(&1, root))
      |> Enum.group_by(fn file -> String.split(file, "/", parts: 3) |> List.last() end)

    entries
    |> Enum.group_by(fn [file | _] -> resolve!(file, root, sources) end)
    |> Enum.flat_map(fn {path, entries} ->
      source = File.read!(Path.join(root, path))
      ast = Code.string_to_quoted!(source, file: path, token_metadata: true, columns: true)

      Enum.map(entries, fn [_, line, column, kind] ->
        column = if column != "", do: String.to_integer(column)
        owner = owner!(ast, String.to_integer(line), column, path)
        {"#{path} #{owner} #{kind}", "#{path}:#{line}"}
      end)
    end)
    |> Enum.sort()
  end

  # Both the process status and a complete report are required. In particular,
  # an unrecognized location, a skipped warning or a partial log must fail CI.
  defp validate!(output, status, count) do
    complete =
      case {status, count} do
        {0, 0} -> "done (passed successfully)"
        {2, n} when n > 0 -> "done (warnings were emitted)"
        _ -> raise "Dialyzer exited with status #{status} and #{count} parseable warnings"
      end

    unless Regex.scan(@summary, output, capture: :all_but_first) == [[to_string(count)]] and
             complete in String.split(output, "\n") and
             length(Regex.scan(~r/^_{80}$/m, output)) == count do
      raise "Dialyzer report is incomplete or contains unrecognized or skipped diagnostics"
    end
  end

  # Dialyxir can report paths relative to the compilation directory of an
  # umbrella child. Never guess between two apps with the same relative path.
  defp resolve!(file, root, sources) do
    relative = Path.relative_to(file, root)

    case String.split(relative, "/", parts: 3) do
      ["apps", _, suffix] ->
        if relative in Map.get(sources, suffix, []),
          do: relative,
          else: raise("Unknown source #{file}")

      _ ->
        case Map.get(sources, relative) do
          [path] -> path
          _ -> raise "Missing or ambiguous source #{file}"
        end
    end
  end

  defp owner!(ast, line, column, path) do
    {_, {modules, owner}} =
      Macro.prewalk(ast, {[], nil}, fn
        {tag, meta, [head | _]} = node, acc
        when tag in [:defmodule, :@] or tag in @definitions ->
          if contains?(meta, line, column),
            do: {node, declaration(tag, head, acc)},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    if modules == [], do: raise("No enclosing module for #{path}:#{line}")
    Enum.join(modules ++ [owner || "<module>"], ".")
  end

  defp contains?(meta, line, column) do
    last = meta[:end] || meta[:end_of_expression]

    from =
      meta[:line] < line or (meta[:line] == line and (is_nil(column) or meta[:column] <= column))

    to =
      cond do
        is_nil(last) -> line == meta[:line]
        line == last[:line] -> is_nil(column) or column <= last[:column]
        true -> line < last[:line]
      end

    from and to
  end

  defp declaration(:defmodule, head, {modules, _}),
    do: {modules ++ [Macro.to_string(head)], nil}

  defp declaration(:@, {attr, _, [expr]}, {modules, _}) when attr in @contracts,
    do: {modules, "@#{attr}:" <> signature(expr)}

  defp declaration(:@, _, acc), do: acc
  defp declaration(_, head, {modules, _}), do: {modules, signature(head)}

  defp signature({tag, _, [head | _]}) when tag in [:when, :"::"], do: signature(head)
  defp signature({name, _, args}) when is_atom(name), do: "#{name}/#{length(args || [])}"
end
