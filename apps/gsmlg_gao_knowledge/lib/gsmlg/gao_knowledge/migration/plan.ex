defmodule GSMLG.GaoKnowledge.Migration.Plan do
  @moduledoc false

  alias GSMLG.GaoKnowledge.Archive
  alias GSMLG.GaoKnowledge.Migration.{Frontmatter, References}
  alias GSMLG.GaoKnowledge.Okf

  def build(source, path_map) when is_map(path_map) do
    notes = Enum.sort_by(source.notes, & &1["id"])
    attachments = Enum.sort_by(source.attachments, & &1["id"])
    settings = Enum.sort_by(source.labels, &{&1["name"], &1["id"]})
    categories = Enum.sort_by(source.categories, & &1["position"])

    with [] <- Map.keys(path_map) -- Enum.map(notes, & &1["id"]) do
      note_paths = Map.new(notes, &{&1["id"], note_path(&1, path_map)})
      referenced = referenced_destinations(notes, attachments, note_paths)
      assets = Enum.map(attachments, &attachment(&1, note_paths, path_map, referenced))
      routes = References.routes(assets, note_paths)

      items =
        Enum.map(notes, &document(&1, note_paths, routes)) ++
          [catalog(settings, categories)] ++ assets

      diagnostics = Enum.flat_map(items, & &1.diagnostics) ++ collisions(items)

      {:ok,
       %{
         source_identity: source.source_identity,
         checkpoint:
           fingerprint(
             {source.source_identity, notes, attachments, settings, categories, source.history}
           ),
         items: items,
         history: source.history,
         diagnostics: diagnostics
       }}
    else
      unknown -> {:error, {:unknown_note_paths, Enum.sort(unknown)}}
    end
  end

  def build(_source, _path_map), do: {:error, :invalid_path_map}

  def digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  def fingerprint(value), do: value |> :erlang.term_to_binary([:deterministic]) |> digest()

  defp note_path(%{"deleted_at" => deleted}, _paths) when not is_nil(deleted), do: :retained
  defp note_path(%{"id" => id}, paths), do: target_note_path(id, paths)

  defp target_note_path(id, paths) do
    path = Map.get(paths, id, "notes/" <> id <> ".md")

    if canonical?(path) and String.ends_with?(path, ".md") and
         Path.basename(path) not in ["index.md", "log.md"],
       do: {:ok, path},
       else: {:error, "invalid_note_path", path}
  end

  defp referenced_destinations(notes, attachments, note_paths) do
    if Enum.any?(attachments, &(note_paths[&1["note_id"]] == :retained)) do
      notes
      |> Enum.flat_map(fn note ->
        case note_paths[note["id"]] do
          {:ok, path} ->
            document = Okf.parse(path, note["content"])

            References.absolute_destinations(document.body) ++
              Frontmatter.absolute_destinations(document.frontmatter)

          _ ->
            []
        end
      end)
      |> Map.new(&{&1, true})
    else
      %{}
    end
  end

  defp attachment(%{"id" => id, "note_id" => note_id} = asset, note_paths, path_map, referenced) do
    item = item("attachment", id, asset, nil, asset["mime"])

    with {:ok, document} <- attachment_document(note_id, asset, note_paths, path_map, referenced),
         {:ok, path} <- asset_path(document, asset["original_path"]),
         nil <- asset["error"] do
      %{item | path: path, digest: asset["digest"]}
    else
      :retained -> %{item | state: "retained"}
      {:error, code, path} -> invalid(item, code, %{path: path})
      code when is_binary(code) -> invalid(item, code)
    end
  end

  defp attachment_document(note_id, asset, note_paths, path_map, referenced) do
    case Map.fetch!(note_paths, note_id) do
      :retained ->
        if Enum.any?(
             References.attachment_routes(asset),
             &Map.has_key?(referenced, &1)
           ),
           do: target_note_path(note_id, path_map),
           else: :retained

      current ->
        current
    end
  end

  defp asset_path(document, relative) when is_binary(relative) do
    relative = String.replace_prefix(relative, "./", "")

    if canonical?(relative) do
      {:ok, String.replace_suffix(document, ".md", "") <> "/" <> relative}
    else
      {:error, "invalid_attachment_path", relative}
    end
  end

  defp asset_path(_document, relative), do: {:error, "invalid_attachment_path", relative}

  defp canonical?(path) when is_binary(path) do
    String.valid?(path) and not String.contains?(path, [<<0>>, "\\", "\r", "\n"]) and
      not Regex.match?(~r/\A[a-zA-Z][a-zA-Z0-9+.-]*:/, path) and
      Enum.all?(String.split(path, "/"), &(&1 != "" and not String.starts_with?(&1, ".")))
  end

  defp canonical?(_path), do: false

  defp document(%{"id" => id, "content" => original} = note, note_paths, routes) do
    metadata = Map.delete(note, "content")
    item = item("note", id, metadata, original, "text/markdown; charset=utf-8")

    case Map.fetch!(note_paths, id) do
      :retained -> %{item | state: "retained"}
      {:error, code, path} -> invalid(item, code, %{path: path})
      {:ok, path} -> convert(%{item | path: path}, routes)
    end
  end

  defp convert(item, routes) do
    with true <- is_binary(item.original) and String.valid?(item.original),
         parsed <- Okf.parse(item.path, item.original),
         {:ok, fields} <- fields(parsed, item.metadata),
         {:ok, parsed, metadata_rewrites} <- Frontmatter.rewrite(parsed, item.identity, routes),
         {:ok, body, rewrites, unknown} <-
           References.rewrite(parsed.body, item.identity, item.path, routes),
         {:ok, bytes} <- envelope(parsed, fields, body) do
      metadata = Map.put(item.metadata, "reference_rewrites", metadata_rewrites ++ rewrites)

      diagnostics =
        Enum.map(unknown, fn target ->
          diagnostic(item, "unresolved_reference", :warning, %{target: target})
        end)

      %{item | bytes: bytes, digest: digest(bytes), metadata: metadata, diagnostics: diagnostics}
    else
      false -> invalid(item, "invalid_utf8")
      {:error, code} -> invalid(item, code)
      {:error, code, details} -> invalid(item, code, details)
    end
  end

  defp fields(%{frontmatter_status: :invalid}, _note), do: {:error, "malformed_frontmatter"}

  defp fields(parsed, note) do
    authored = parsed.frontmatter || %{}

    portable = %{
      "x-gsmlg-legacy" => Map.drop(note, ["labels"]),
      "x-gsmlg-labels" => note["labels"]
    }

    conflicts =
      Enum.filter(Map.keys(portable), fn key ->
        Map.has_key?(authored, key) and authored[key] != portable[key]
      end)

    with :ok <- validate_type(authored),
         [] <- Enum.sort(conflicts) do
      defaults = Map.merge(portable, %{"title" => note["title"], "type" => "Note"})
      {:ok, Map.drop(defaults, Map.keys(authored))}
    else
      {:error, _} = error -> error
      conflicts -> {:error, "frontmatter_conflict", %{fields: conflicts}}
    end
  end

  defp validate_type(%{"type" => value}) do
    if is_binary(value) and String.trim(value) != "",
      do: :ok,
      else: {:error, "invalid_existing_type"}
  end

  defp validate_type(_authored), do: :ok

  defp envelope(%{frontmatter_status: :absent, path: path}, fields, body) do
    bytes = "---\n" <> block_fields(fields, "\n") <> "---\n" <> body
    verify_envelope(path, fields, body, bytes)
  end

  defp envelope(parsed, fields, body) when map_size(fields) == 0 do
    prefix = binary_part(parsed.raw, 0, parsed.body_offset)
    {:ok, prefix <> body}
  end

  defp envelope(parsed, fields, body) do
    {first_line_end, _} = :binary.match(parsed.raw, "\n")
    inserted_at = first_line_end + 1
    prefix = binary_part(parsed.raw, 0, inserted_at)
    newline = if String.ends_with?(prefix, "\r\n"), do: "\r\n", else: "\n"
    remaining = binary_part(parsed.raw, inserted_at, parsed.body_offset - inserted_at)
    header = prefix <> insert_fields(remaining, fields, parsed.frontmatter, newline)
    verify_envelope(parsed.path, Map.merge(parsed.frontmatter, fields), body, header <> body)
  end

  defp insert_fields(raw, fields, authored, newline) do
    case Regex.run(~r/\A(?:\s|#[^\r\n]*)*\{/u, raw, return: :index) do
      [{0, offset}] ->
        before = binary_part(raw, 0, offset)
        after_opening = binary_part(raw, offset, byte_size(raw) - offset)
        separator = if map_size(authored) == 0, do: "", else: ", "
        before <> flow_fields(fields) <> separator <> after_opening

      nil ->
        block_fields(fields, newline) <> raw
    end
  end

  defp block_fields(fields, newline) do
    fields
    |> Enum.sort()
    |> Enum.map_join(fn {key, value} -> key <> ": " <> JSON.encode!(value) <> newline end)
  end

  defp flow_fields(fields) do
    fields
    |> Enum.sort()
    |> Enum.map_join(", ", fn {key, value} -> key <> ": " <> JSON.encode!(value) end)
  end

  defp verify_envelope(path, expected, body, bytes) do
    case Okf.parse(path, bytes) do
      %{frontmatter_status: :valid, frontmatter: ^expected, body: ^body} ->
        {:ok, bytes}

      _ ->
        {:error, "unverifiable_frontmatter_conversion"}
    end
  end

  defp catalog(settings, categories) do
    fields = %{
      "x-gsmlg-label-settings" => settings,
      "x-gsmlg-category-settings" => categories
    }

    bytes = "---\n" <> block_fields(fields, "\n") <> "---\n"
    item = item("catalog", "index", fields, nil, "text/markdown; charset=utf-8")
    item = %{item | path: "index.md"}

    case verify_envelope(item.path, fields, "", bytes) do
      {:ok, bytes} -> %{item | bytes: bytes, digest: digest(bytes)}
      {:error, code} -> invalid(item, code)
    end
  end

  defp collisions(items) do
    paths = items |> Enum.reject(&is_nil(&1.path)) |> Enum.map(& &1.path)

    duplicate =
      items
      |> Enum.reject(&is_nil(&1.path))
      |> Enum.group_by(& &1.path)
      |> Enum.sort()
      |> Enum.flat_map(fn
        {_path, [_item]} ->
          []

        {path, conflicts} ->
          [
            %{
              code: "target_collision",
              path: path,
              severity: :error,
              items: Enum.map(conflicts, &{&1.kind, &1.identity})
            }
          ]
      end)

    case Archive.validate_paths(Enum.sort(Enum.uniq(paths))) do
      :ok ->
        duplicate

      {:error, errors} ->
        duplicate ++
          Enum.map(errors, &Map.merge(&1, %{code: Atom.to_string(&1.code), severity: :error}))
    end
  end

  defp item(kind, identity, metadata, original, content_type) do
    %{
      kind: kind,
      identity: identity,
      path: nil,
      digest: nil,
      bytes: nil,
      original: original,
      content_type: content_type,
      metadata: metadata,
      state: "pending",
      diagnostics: []
    }
  end

  defp invalid(item, code, extra \\ %{}),
    do: %{item | state: "invalid", diagnostics: [diagnostic(item, code, :error, extra)]}

  defp diagnostic(item, code, severity, extra) do
    Map.merge(%{code: code, severity: severity, kind: item.kind, identity: item.identity}, extra)
  end
end
