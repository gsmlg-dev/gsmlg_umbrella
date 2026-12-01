defmodule GSMLG.GaoKnowledge.Links do
  @moduledoc "Resolves OKF references inside a bundle and projects Markdown and metadata links."

  alias GSMLG.GaoKnowledge.{Okf, Path}

  @scheme ~r/\A[A-Za-z][A-Za-z0-9+.-]*:/
  @malformed_uri ~r/%(?![0-9A-Fa-f]{2})|[\x00-\x20\x7f\\]/
  @max_markdown_bytes 4_194_304

  @doc "Resolves a URI reference against a file path, with no filesystem access."
  def resolve(source, target) when is_binary(target) do
    cond do
      not String.valid?(target) or Regex.match?(@malformed_uri, target) ->
        {:error, :invalid_target}

      String.starts_with?(target, "//") or Regex.match?(@scheme, target) ->
        {:external, :uri}

      true ->
        resolve_internal(source, target)
    end
  end

  def resolve(_, _), do: {:error, :invalid_target}

  defp resolve_internal(source, target) do
    {before_fragment, fragment} = split_once(target, "#")
    {path, query} = split_once(before_fragment, "?")

    with {:ok, ^source} <- Path.validate(source),
         {:ok, fragment} <- decode_fragment(fragment),
         {:ok, resolved, directory?} <- resolve_path(source, path) do
      {:ok, %{path: resolved, fragment: fragment, query: query, directory?: directory?}}
    end
  end

  defp split_once(binary, delimiter) do
    case :binary.split(binary, delimiter) do
      [before, after_delimiter] -> {before, after_delimiter}
      [before] -> {before, nil}
    end
  end

  defp decode_fragment(nil), do: {:ok, nil}

  defp decode_fragment(fragment) do
    decoded = URI.decode(fragment)

    if String.valid?(decoded) and :binary.match(decoded, <<0>>) == :nomatch do
      {:ok, decoded}
    else
      {:error, :invalid_target}
    end
  end

  defp resolve_path(source, ""), do: {:ok, source, false}
  defp resolve_path(_, "/"), do: {:ok, "", true}

  defp resolve_path(source, path) do
    {base, relative} =
      case path do
        <<"/", relative::binary>> -> {[], relative}
        relative -> {source |> Path.segments() |> Enum.reverse() |> tl(), relative}
      end

    directory? = String.ends_with?(relative, "/")
    segments = Path.segments(relative)
    segments = if directory?, do: Enum.drop(segments, -1), else: segments

    with {:ok, parts} <- resolve_segments(segments, base) do
      last = List.last(segments)
      directory? = directory? or URI.decode(last) in [".", ".."]
      resolved = parts |> Enum.reverse() |> Enum.join("/")
      validate_target(resolved, directory?)
    end
  end

  defp resolve_segments([], path), do: {:ok, path}

  defp resolve_segments([segment | rest], base) do
    case URI.decode(segment) do
      "." ->
        resolve_segments(rest, base)

      ".." when base == [] ->
        {:external, :outside_bundle}

      ".." ->
        resolve_segments(rest, tl(base))

      part ->
        if part != "" and String.valid?(part) and not String.contains?(part, ["/", "\\", <<0>>]) do
          resolve_segments(rest, [part | base])
        else
          {:error, :invalid_target}
        end
    end
  end

  defp validate_target("", true), do: {:ok, "", true}

  defp validate_target(resolved, directory?) do
    with {:ok, ^resolved} <- Path.validate(resolved),
         false <- Path.excluded?(resolved) do
      {:ok, resolved, directory?}
    else
      true -> {:error, :excluded_target}
      _ -> {:error, :invalid_target}
    end
  end

  @doc """
  Returns reference rows with raw destinations and resolved exact target paths.
  Pass a complete inventory (a map from exact paths to file kinds) to classify
  internal destinations and identify broken links. With no inventory, internal
  references still resolve and can be classified later against current state.
  """
  def project(%Okf{} = file, inventory \\ nil) do
    {references, diagnostics} = markdown(file)
    index = inventory_index(inventory)

    (references ++ path_fields(file))
    |> Enum.map(&project_reference(file, &1, index))
    |> Kernel.++(diagnostics)
  end

  defp markdown(%Okf{body_projection: body})
       when is_binary(body) and byte_size(body) <= @max_markdown_bytes do
    case MDEx.parse_document(body, extension: [table: true, footnotes: true]) do
      {:ok, document} -> {document |> collect([]) |> Enum.reverse(), []}
      {:error, _} -> {[], [parse_diagnostic(:invalid_markdown)]}
    end
  end

  defp markdown(%Okf{body_projection: body}) when is_binary(body) do
    {[], [parse_diagnostic(:limit_exceeded)]}
  end

  defp markdown(_), do: {[], []}

  defp collect(%MDEx.Link{url: url, nodes: nodes}, result) do
    Enum.reduce(nodes, [{:markdown, url} | result], &collect/2)
  end

  defp collect(%MDEx.Image{url: url}, result), do: [{:image, url} | result]
  defp collect(%{nodes: nodes}, result), do: Enum.reduce(nodes, result, &collect/2)
  defp collect(_, result), do: result

  defp path_fields(%Okf{kind: :concept, frontmatter_projection: frontmatter, metadata: metadata}) do
    [
      {["resource"], frontmatter["resource"]},
      {["computation"], frontmatter["computation"]},
      {["executor", "resource"], metadata.executor && metadata.executor["resource"]},
      {["attester", "resource"], metadata.attester && metadata.attester["resource"]},
      {["superseded_by"], frontmatter["superseded_by"]}
    ]
    |> Enum.filter(fn {_, target} -> is_binary(target) and target != "" end)
    |> insert_sources(source_resources(frontmatter["sources"]))
  end

  defp path_fields(%Okf{path: "index.md", metadata: %{license: license}})
       when is_binary(license) do
    if path_like?(license), do: [{["license"], license}], else: []
  end

  defp path_fields(_), do: []

  defp insert_sources([{["resource"], _} = resource | rest], sources),
    do: [resource | sources ++ rest]

  defp insert_sources(rest, sources), do: sources ++ rest

  defp source_resources(items) when is_list(items) do
    items
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%{"resource" => resource}, index} when is_binary(resource) ->
        if path_like?(resource), do: [{["sources", index, "resource"], resource}], else: []

      _ ->
        []
    end)
  end

  defp source_resources(source), do: source_resources([source])

  # Resource can also describe a population. Whitespace distinguishes those
  # descriptions from URI references, which encode spaces.
  defp path_like?(value) do
    value != "" and
      (Regex.match?(@scheme, value) or String.contains?(value, ["/", ".", "%", "#", "?"])) and
      not Regex.match?(~r/\s/u, value)
  end

  defp project_reference(file, {origin, raw_target}, inventory) do
    ref = %{
      origin: origin,
      raw_target: raw_target,
      target_path: nil,
      fragment: nil,
      query: nil,
      directory?: false
    }

    case resolve(file.path, raw_target) do
      {:ok, target} ->
        {kind, diagnostic} = target_kind(file, origin, target, inventory)

        Map.merge(ref, %{
          kind: kind,
          diagnostic: diagnostic,
          target_path: target.path,
          fragment: target.fragment,
          query: target.query,
          directory?: target.directory?
        })

      {:external, reason} ->
        Map.merge(ref, %{kind: :external, diagnostic: if(reason == :outside_bundle, do: reason)})

      {:error, reason} ->
        Map.merge(ref, %{kind: :invalid, diagnostic: reason})
    end
  end

  defp target_kind(%Okf{path: path}, origin, %{path: path, directory?: false}, _)
       when origin != :image,
       do: {:self, nil}

  defp target_kind(_, _, _, nil), do: {:unresolved, nil}

  defp target_kind(%Okf{kind: kind}, origin, target, {files, directories}) do
    case {target.directory?, Map.get(files, target.path),
          MapSet.member?(directories, target.path)} do
      {false, :concept, _} when kind == :concept and origin != :image -> {:concept, nil}
      {false, target_kind, _} when target_kind != nil -> {:file, nil}
      {_, _, true} -> {:directory, nil}
      _ -> {:broken, :broken_link}
    end
  end

  defp inventory_index(nil), do: nil

  defp inventory_index(files) do
    files =
      Map.reject(files, fn {path, kind} ->
        kind in [:excluded, :unsupported, nil] or Path.validate(path) != {:ok, path} or
          Path.excluded?(path)
      end)

    directories =
      Enum.reduce(files, MapSet.new([""]), fn {path, _}, acc ->
        path |> Path.segments() |> Enum.drop(-1) |> index_directories("", acc)
      end)

    {files, directories}
  end

  defp index_directories([], _, acc), do: acc

  defp index_directories([part | parts], prefix, acc) do
    directory = prefix <> part
    index_directories(parts, directory <> "/", MapSet.put(acc, directory))
  end

  defp parse_diagnostic(code) do
    %{
      origin: :markdown,
      raw_target: nil,
      target_path: nil,
      fragment: nil,
      query: nil,
      directory?: false,
      kind: :invalid,
      diagnostic: code
    }
  end
end
