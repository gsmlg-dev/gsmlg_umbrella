defmodule GSMLG.GaoKnowledge.Okf do
  @moduledoc """
  Reads OKF v0.3 files without changing the stored source. A parse result carries
  the full input bytes and separate fields suitable for PostgreSQL projections.
  """

  alias GSMLG.GaoKnowledge.Okf.{Metadata, Projection}
  alias GSMLG.GaoKnowledge.Path

  @enforce_keys [:path, :kind, :raw]
  defstruct [
    :path,
    :kind,
    :raw,
    :body,
    :body_offset,
    :body_projection,
    :frontmatter,
    :frontmatter_raw,
    :frontmatter_projection,
    :concept_id,
    frontmatter_status: :absent,
    metadata: %{},
    diagnostics: []
  ]

  @type t :: %__MODULE__{path: String.t(), kind: atom(), raw: binary()}

  @default_yaml_bytes 65_536
  @default_yaml_depth 32
  @default_yaml_nodes 10_000
  @log_parse_bytes 1_048_576
  @max_diagnostics 30
  @max_diagnostic_bytes 8_192

  @doc "Bounds an API diagnostic list by count and encoded JSON size, preserving order."
  def bounded_diagnostics(diagnostics) do
    # Reserve the closing bracket and account for the opening bracket or comma per entry.
    take_diagnostics(diagnostics, @max_diagnostics, @max_diagnostic_bytes - 1, [])
  end

  defp take_diagnostics([], _, _, acc), do: {Enum.reverse(acc), false}
  defp take_diagnostics(_, 0, _, acc), do: {Enum.reverse(acc), true}

  defp take_diagnostics([item | rest], count, bytes, acc) do
    remaining = bytes - byte_size(Jason.encode!(item)) - 1

    if remaining < 0,
      do: {Enum.reverse(acc), true},
      else: take_diagnostics(rest, count - 1, remaining, [item | acc])
  end

  @spec parse(String.t(), binary(), keyword()) :: t()
  def parse(path, raw, opts \\ []) when is_binary(path) and is_binary(raw) do
    case Path.validate(path) do
      {:ok, ^path} ->
        parse_file(%__MODULE__{path: path, kind: Path.format(path), raw: raw}, opts)

      {:error, _reason} ->
        %__MODULE__{
          path: path,
          kind: :unsupported,
          raw: raw,
          diagnostics: [%{code: :unsupported_path}]
        }
    end
  end

  @spec fresh?(t(), DateTime.t()) :: boolean()
  def fresh?(%__MODULE__{metadata: metadata}, %DateTime{} = now) do
    case Map.get(metadata, :stale_after) do
      nil -> true
      :invalid -> false
      deadline -> DateTime.compare(now, deadline) == :lt
    end
  end

  defp parse_file(%{kind: kind} = file, _) when kind in [:excluded, :asset], do: file

  defp parse_file(file, opts) do
    if String.valid?(file.raw) do
      file
      |> parse_frontmatter(opts)
      |> classify()
      |> project()
    else
      %{file | diagnostics: [%{code: :invalid_utf8}]}
    end
  end

  defp parse_frontmatter(file, opts) do
    case opening_delimiter(file.raw) do
      {:ok, rest, opening_size} -> parse_envelope(file, rest, opening_size, opts)
      :absent -> %{file | body: file.raw, body_offset: 0}
    end
  end

  defp opening_delimiter(<<"---\r\n", rest::binary>>), do: {:ok, rest, 5}
  defp opening_delimiter(<<"---\n", rest::binary>>), do: {:ok, rest, 4}
  defp opening_delimiter("---"), do: {:ok, "", 3}
  defp opening_delimiter(_), do: :absent

  defp parse_envelope(%{path: path, kind: kind} = file, _, _, _)
       when kind == :log or (kind == :index and path != "index.md") do
    %{
      file
      | body: file.raw,
        body_offset: 0,
        frontmatter_status: :invalid,
        diagnostics: [%{code: :reserved_frontmatter}]
    }
  end

  defp parse_envelope(file, rest, opening_size, opts) do
    case Regex.run(~r/^---(?:\r?\n|\z)/m, rest, return: :index) do
      [{yaml_size, delimiter_size}] ->
        offset = opening_size + yaml_size + delimiter_size
        yaml = binary_part(rest, 0, yaml_size)
        body = binary_part(file.raw, offset, byte_size(file.raw) - offset)

        file
        |> Map.merge(%{body: body, body_offset: offset, frontmatter_raw: yaml})
        |> parse_yaml(yaml, opts)

      nil ->
        %{
          file
          | body: file.raw,
            frontmatter_raw: rest,
            frontmatter_status: :invalid,
            diagnostics: [%{code: :unclosed_frontmatter}]
        }
    end
  end

  defp parse_yaml(file, yaml, opts) do
    limit = Keyword.get(opts, :max_yaml_bytes, @default_yaml_bytes)

    if byte_size(yaml) > limit do
      invalid_frontmatter(file, [%{code: :limit_exceeded, limit: :max_yaml_bytes, maximum: limit}])
    else
      limits = [
        max_depth: Keyword.get(opts, :max_yaml_depth, @default_yaml_depth),
        max_nodes: Keyword.get(opts, :max_yaml_nodes, @default_yaml_nodes)
      ]

      case Formata.Codec.YAML.decode(yaml, limits) do
        {:ok, value} when is_map(value) ->
          %{file | frontmatter: value, frontmatter_status: :valid}

        {:ok, _} ->
          invalid_frontmatter(file, [%{code: :frontmatter_not_mapping}])

        {:error, errors} ->
          invalid_frontmatter(file, Enum.map(errors, &yaml_diagnostic/1))
      end
    end
  end

  defp invalid_frontmatter(file, diagnostics) do
    %{file | frontmatter_status: :invalid, diagnostics: file.diagnostics ++ diagnostics}
  end

  defp yaml_diagnostic(error) do
    %{
      code: error.code,
      message: Projection.diagnostic_text(error.message),
      field: Enum.map(error.path || [], &Projection.diagnostic_text/1),
      location: if(error.location, do: Map.update!(error.location, :line, &(&1 + 1)))
    }
  end

  defp classify(%{kind: :markdown, frontmatter: %{"type" => type}} = file) do
    case type do
      value when value in [nil, "", []] ->
        file

      value when is_binary(value) ->
        if String.trim(value) == "" do
          invalid_type(file)
        else
          %{file | kind: :concept, concept_id: Path.without_markdown_suffix(file.path)}
        end

      _ ->
        invalid_type(file)
    end
  end

  defp classify(file), do: file

  defp invalid_type(file) do
    diagnostic = %{
      code: :invalid_metadata,
      field: ["type"],
      message: "Expected a non-empty string"
    }

    %{file | diagnostics: file.diagnostics ++ [diagnostic]}
  end

  defp project(file) do
    {frontmatter, frontmatter_diagnostics} = Projection.jsonb(file.frontmatter)
    {body, body_diagnostics} = Projection.text(file.body)
    {metadata, metadata_diagnostics} = metadata(file, frontmatter)

    %{
      file
      | frontmatter_projection: frontmatter,
        body_projection: body,
        metadata: metadata,
        diagnostics:
          file.diagnostics ++ frontmatter_diagnostics ++ body_diagnostics ++ metadata_diagnostics
    }
  end

  defp metadata(%{kind: :concept, frontmatter: raw}, frontmatter),
    do: Metadata.concept(frontmatter, raw)

  defp metadata(%{path: "index.md"}, frontmatter), do: Metadata.bundle(frontmatter)

  defp metadata(%{kind: :log, frontmatter_status: :absent, body: body}, _)
       when byte_size(body) <= @log_parse_bytes do
    Metadata.log(body)
  end

  defp metadata(%{kind: :log, frontmatter_status: :absent}, _) do
    {%{}, [%{code: :limit_exceeded, limit: :max_log_bytes, maximum: @log_parse_bytes}]}
  end

  defp metadata(_, _), do: {%{}, []}
end
