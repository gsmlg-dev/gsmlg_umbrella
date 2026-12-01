defmodule GSMLG.GaoKnowledge.Migration.Frontmatter do
  @moduledoc false

  alias GSMLG.GaoKnowledge.Migration.References
  alias GSMLG.GaoKnowledge.Okf

  @yaml_limits [max_depth: 32, max_nodes: 10_000]

  @fields [
    ["resource"],
    ["computation"],
    ["executor", "resource"],
    ["attester", "resource"],
    ["superseded_by"]
  ]

  # Keep authored paths here. A single source mapping has no sequence index in
  # its YAML even though OKF normalizes it to a one-item list for projections.
  def references(frontmatter) when is_map(frontmatter) do
    sources =
      case frontmatter["sources"] do
        items when is_list(items) ->
          for {_item, index} <- Enum.with_index(items), do: ["sources", index, "resource"]

        %{} ->
          [["sources", "resource"]]

        _ ->
          []
      end

    for field <- @fields ++ sources,
        value = value_at(frontmatter, field),
        is_binary(value) and value != "",
        do: {field, value}
  end

  def references(_frontmatter), do: []

  def absolute_destinations(frontmatter) do
    for {_field, "/" <> _ = value} <- references(frontmatter),
        not String.starts_with?(value, "//"),
        [path | _] = String.split(value, ~r/[?#]/, parts: 2),
        not Regex.match?(~r/%(?![0-9a-fA-F]{2})/, path),
        do: URI.decode(path)
  end

  def rewrite(%{frontmatter_status: :absent} = parsed, _note_id, _routes),
    do: {:ok, parsed, []}

  def rewrite(parsed, note_id, routes) do
    mapped =
      for {field, target} <- references(parsed.frontmatter),
          {:mapped, replacement} <- [References.resolve(target, note_id, parsed.path, routes)],
          target != replacement,
          do: {field, target, replacement}

    rewrite_mapped(parsed, mapped)
  end

  defp rewrite_mapped(parsed, []), do: {:ok, parsed, []}

  defp rewrite_mapped(parsed, mapped) do
    with {:ok, [formata_yaml_doc: root]} <-
           Formata.YAML.Reader.read_nodes_from_string(
             parsed.frontmatter_raw,
             @yaml_limits ++ [max_documents: 1, max_parser_depth: 33, max_parser_nodes: 10_000]
           ),
         {:ok, changes} <- changes(parsed.frontmatter_raw, root, mapped),
         {:ok, yaml} <- apply_changes(parsed.frontmatter_raw, changes),
         expected <- Enum.reduce(mapped, parsed.frontmatter, &put_reference/2),
         {:ok, ^expected} <- Formata.Codec.YAML.decode(yaml, @yaml_limits),
         raw <- replace_yaml(parsed, yaml),
         %{frontmatter: ^expected, body: body} = updated <- Okf.parse(parsed.path, raw),
         true <- body == parsed.body do
      journal =
        Enum.map(changes, fn {offset, size, replacement, field, target} ->
          %{
            "field" => field,
            "target" => target,
            "from" => binary_part(parsed.frontmatter_raw, offset, size),
            "to" => replacement
          }
        end)

      {:ok, updated, journal}
    else
      {:error, %{field: _} = details} ->
        {:error, "unverifiable_frontmatter_reference", details}

      _ ->
        {field, target, _replacement} = hd(mapped)
        {:error, "unverifiable_frontmatter_reference", %{field: field, target: target}}
    end
  end

  defp changes(yaml, root, mapped) do
    Enum.reduce_while(mapped, {:ok, []}, fn {field, target, replacement}, {:ok, changes} ->
      with {:formata_yaml_str, _, _, location, ^target} <- node_at(root, field),
           {:ok, offset} <- offset(yaml, location),
           {:ok, size, encoded} <-
             scalar(yaml, offset, location[:scalar_style], target, replacement) do
        {:cont, {:ok, [{offset, size, encoded, field, target} | changes]}}
      else
        _ -> {:halt, {:error, %{field: field, target: target}}}
      end
    end)
  end

  defp node_at(node, []), do: node

  defp node_at({:formata_yaml_map, _, _, _, pairs}, [key | rest]) do
    case Enum.find(pairs, fn
           {{:formata_yaml_str, _, _, _, value}, _} -> value == key
           _ -> false
         end) do
      {_key, value} -> node_at(value, rest)
      nil -> nil
    end
  end

  defp node_at({:formata_yaml_seq, _, _, _, items, _}, [index | rest])
       when is_integer(index),
       do: node_at(Enum.at(items, index), rest)

  defp node_at(_, _), do: nil

  defp offset(yaml, location) do
    before = yaml |> :binary.split("\n", [:global]) |> Enum.take(location[:line] - 1)
    line_offset = Enum.reduce(before, 0, &(byte_size(&1) + 1 + &2))
    line = yaml |> :binary.split("\n", [:global]) |> Enum.at(location[:line] - 1)

    if is_binary(line) do
      prefix = line |> String.codepoints() |> Enum.take(location[:column] - 1) |> Enum.join()
      {:ok, line_offset + byte_size(prefix)}
    else
      :error
    end
  end

  defp scalar(yaml, offset, :plain, target, replacement) do
    rest = binary_part(yaml, offset, byte_size(yaml) - offset)

    if String.starts_with?(rest, target) and not String.contains?(target, ["\n", "\r"]) do
      {:ok, byte_size(target), replacement}
    else
      :error
    end
  end

  defp scalar(yaml, offset, style, _target, replacement)
       when style in [:single_quoted, :double_quoted] do
    rest = binary_part(yaml, offset, byte_size(yaml) - offset)

    regex =
      if style == :single_quoted,
        do: ~r/\A'(?:''|[^'\r\n])*'/u,
        else: ~r/\A"(?:\\.|[^"\\\r\n])*"/u

    case Regex.run(regex, rest) do
      [raw] ->
        encoded =
          if style == :single_quoted,
            do: "'" <> String.replace(replacement, "'", "''") <> "'",
            else: JSON.encode!(replacement)

        {:ok, byte_size(raw), encoded}

      nil ->
        :error
    end
  end

  defp scalar(_yaml, _offset, _style, _target, _replacement), do: :error

  defp apply_changes(yaml, changes) do
    changes
    |> Enum.sort()
    |> Enum.reduce_while({:ok, 0, []}, fn
      {offset, size, replacement, _field, _target}, {:ok, previous, acc}
      when offset >= previous ->
        fragment = binary_part(yaml, previous, offset - previous)
        {:cont, {:ok, offset + size, [replacement, fragment | acc]}}

      _, _ ->
        {:halt, :error}
    end)
    |> case do
      {:ok, offset, acc} ->
        ending = binary_part(yaml, offset, byte_size(yaml) - offset)
        {:ok, IO.iodata_to_binary(Enum.reverse([ending | acc]))}

      :error ->
        :error
    end
  end

  defp replace_yaml(parsed, yaml) do
    opening_size = if String.starts_with?(parsed.raw, "---\r\n"), do: 5, else: 4
    after_yaml = opening_size + byte_size(parsed.frontmatter_raw)
    ending = binary_part(parsed.raw, after_yaml, byte_size(parsed.raw) - after_yaml)
    binary_part(parsed.raw, 0, opening_size) <> yaml <> ending
  end

  defp value_at(value, []), do: value
  defp value_at(value, [key | rest]) when is_map(value), do: value_at(value[key], rest)

  defp value_at(value, [index | rest]) when is_list(value),
    do: value_at(Enum.at(value, index), rest)

  defp value_at(_, _), do: nil

  defp put_reference({field, _target, replacement}, frontmatter),
    do: put_at(frontmatter, field, replacement)

  defp put_at(_value, [], replacement), do: replacement

  defp put_at(value, [key | rest], replacement) when is_map(value),
    do: Map.update!(value, key, &put_at(&1, rest, replacement))

  defp put_at(value, [index | rest], replacement) when is_list(value),
    do: List.update_at(value, index, &put_at(&1, rest, replacement))
end
