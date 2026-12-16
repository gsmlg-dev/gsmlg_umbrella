defmodule GSMLG.GaoKnowledge.DocumentSource do
  @moduledoc "Lossless authoring fields and OKF-validated Markdown assembly."

  alias GSMLG.GaoKnowledge.{Okf, Path}

  @spec fields(String.t(), binary()) :: %{
          frontmatter: binary(),
          body: binary(),
          split?: boolean()
        }
  def fields(path, raw) do
    parsed = Okf.parse(path, raw)

    if yaml_editable?(path) and parsed.frontmatter_status in [:valid, :absent] and
         is_binary(parsed.body) do
      %{frontmatter: parsed.frontmatter_raw || "", body: parsed.body, split?: true}
    else
      %{frontmatter: "", body: raw, split?: false}
    end
  end

  @spec create(String.t(), binary(), binary()) :: {:ok, binary()} | {:error, :invalid_frontmatter}
  def create(path, yaml, body)
      when is_binary(path) and is_binary(yaml) and is_binary(body) do
    with {:ok, metadata} <- yaml_metadata(path, yaml),
         {:ok, yaml} <- create_yaml(path, yaml, metadata) do
      validate(path, assemble(yaml, body, newline(yaml <> body)), :create)
    end
  end

  def create(_path, _yaml, _body), do: {:error, :invalid_frontmatter}

  @spec edit(String.t(), binary(), binary(), binary()) ::
          {:ok, binary()} | {:error, :invalid_frontmatter}
  def edit(path, original, yaml, body)
      when is_binary(path) and is_binary(original) and is_binary(yaml) and is_binary(body) do
    parsed = Okf.parse(path, original)
    fallback = newline(original)
    original_body = if is_binary(parsed.body), do: parsed.body, else: original
    body = restore_newlines(body, original_body, fallback)

    with {:ok, _metadata} <- yaml_metadata(path, yaml) do
      raw =
        cond do
          String.trim(yaml) == "" ->
            body

          parsed.frontmatter_status == :valid ->
            edit_envelope(parsed, yaml, body, fallback)

          true ->
            assemble(normalize_newlines(yaml, fallback), body, fallback)
        end

      validate(path, raw, :edit)
    end
  end

  def edit(_path, _original, _yaml, _body), do: {:error, :invalid_frontmatter}

  defp yaml_editable?(path), do: path == "index.md" or Path.format(path) == :markdown

  defp yaml_metadata(path, yaml) do
    cond do
      String.trim(yaml) == "" ->
        {:ok, %{}}

      yaml_editable?(path) ->
        complete_yaml = terminate_line(yaml, newline(yaml))

        case Okf.parse(path, assemble(yaml, "", newline(yaml))) do
          %{
            frontmatter_status: :valid,
            frontmatter_raw: ^complete_yaml,
            body: "",
            frontmatter: metadata
          } ->
            {:ok, metadata}

          _ ->
            {:error, :invalid_frontmatter}
        end

      true ->
        {:error, :invalid_frontmatter}
    end
  end

  defp create_yaml(path, yaml, metadata) do
    defaults =
      if Path.format(path) == :markdown do
        [{"type", "Note"}, {"title", Elixir.Path.basename(path, ".md")}]
        |> Enum.reject(fn {key, _value} -> Map.has_key?(metadata, key) end)
      else
        []
      end

    append_defaults(path, yaml, metadata, defaults)
  end

  defp append_defaults(_path, yaml, _metadata, []), do: {:ok, yaml}

  defp append_defaults(path, yaml, metadata, defaults) do
    separator = newline(yaml)

    additions =
      Enum.map_join(defaults, separator, fn {key, value} -> "#{key}: #{Jason.encode!(value)}" end)

    candidate =
      if String.trim(yaml) == "",
        do: additions <> separator,
        else: terminate_line(yaml, separator) <> additions <> separator

    expected = Map.merge(metadata, Map.new(defaults))

    case yaml_metadata(path, candidate) do
      {:ok, ^expected} -> {:ok, candidate}
      _ -> encode_new_metadata(expected)
    end
  end

  # A new flow-style mapping cannot accept appended block keys. Encoding only
  # this creation case preserves its values; existing documents never use it.
  defp encode_new_metadata(metadata) do
    case Formata.Codec.YAML.encode(metadata) do
      {:ok, "---\n" <> yaml} -> {:ok, yaml}
      _ -> {:error, :invalid_frontmatter}
    end
  end

  defp edit_envelope(parsed, yaml, body, fallback) do
    opening_size = if String.starts_with?(parsed.raw, "---\r\n"), do: 5, else: 4
    opening = binary_part(parsed.raw, 0, opening_size)
    closing_offset = opening_size + byte_size(parsed.frontmatter_raw)
    closing = binary_part(parsed.raw, closing_offset, parsed.body_offset - closing_offset)
    closing = if body != "" and closing == "---", do: closing <> fallback, else: closing
    yaml = restore_newlines(yaml, parsed.frontmatter_raw, fallback)
    opening <> terminate_line(yaml, fallback) <> closing <> body
  end

  defp assemble(yaml, body, separator) do
    if String.trim(yaml) == "" do
      body
    else
      "---" <> separator <> terminate_line(yaml, separator) <> "---" <> separator <> body
    end
  end

  defp validate(path, raw, mode) do
    parsed = Okf.parse(path, raw)

    if parsed.frontmatter_status == :invalid or invalid_type?(parsed, mode) or
         Enum.any?(parsed.diagnostics, &(&1.code in [:invalid_utf8, :unsupported_path])) do
      {:error, :invalid_frontmatter}
    else
      {:ok, raw}
    end
  end

  defp invalid_type?(parsed, mode) do
    explicit_type? =
      parsed.frontmatter_status == :valid and Map.has_key?(parsed.frontmatter, "type")

    Path.format(parsed.path) == :markdown and (mode == :create or explicit_type?) and
      parsed.kind != :concept
  end

  defp terminate_line(value, separator) do
    if String.ends_with?(value, ["\n", "\r"]), do: value, else: value <> separator
  end

  @doc "Reapply the authored line endings after an HTML textarea normalizes them."
  def restore_newlines(value, original, fallback \\ "\n") do
    previous = normalize_newlines(original, "\n")
    edited = normalize_newlines(value, "\n")
    default = newline(original, fallback)

    cond do
      edited == previous -> original
      String.replace(previous, "\n", default) == original -> String.replace(edited, "\n", default)
      true -> restore_mixed(edited, previous, original, default)
    end
  end

  # Keep the original separator for each line. Inserted lines inherit the
  # adjacent style, and unchanged trailing lines keep their own separators
  # even when earlier lines were inserted or removed.
  defp restore_mixed(edited, previous, original, default) do
    endings =
      for {offset, size} <- :binary.matches(original, ["\r\n", "\r", "\n"]),
          do: binary_part(original, offset, size)

    lines = :binary.split(edited, "\n", [:global])
    count = length(lines) - 1
    delta = count - length(endings)

    endings =
      if delta == 0 do
        endings
      else
        prefix = :binary.longest_common_prefix([edited, previous])

        remaining =
          for text <- [edited, previous], do: binary_part(text, prefix, byte_size(text) - prefix)

        common = :binary.longest_common_suffix(remaining)
        tail = binary_part(edited, byte_size(edited) - common, common)
        trailing = length(:binary.matches(tail, "\n"))
        {left, right} = Enum.split(endings, min(count, length(endings)) - trailing)
        added = List.duplicate(List.last(left) || List.first(right) || default, max(delta, 0))
        left ++ added ++ Enum.drop(right, max(-delta, 0))
      end

    Enum.zip_with(lines, endings ++ [""], &[&1, &2]) |> IO.iodata_to_binary()
  end

  defp normalize_newlines(value, separator),
    do:
      value
      |> String.replace("\r\n", "\n")
      |> String.replace("\r", "\n")
      |> String.replace("\n", separator)

  defp newline(value, fallback \\ "\n") do
    case Regex.run(~r/\r\n|\n|\r/, value) do
      [separator] -> separator
      nil -> fallback
    end
  end
end
