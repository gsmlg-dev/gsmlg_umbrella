defmodule GSMLG.GaoKnowledge.Migration.Compatibility do
  @moduledoc false

  import Plug.Conn

  alias GSMLG.GaoKnowledge.{ExternalIndex, Files, Migration, Okf}
  alias GSMLG.GaoKnowledge.Migration.Journal
  alias GSMLG.GaoNote.ByteRange
  alias GSMLG.GaoNote.Compat.LabelSelector

  @inline_types ~w(image/avif image/gif image/jpeg image/png image/webp text/plain)

  def note(bundle, id) do
    with {:ok, mapping} <- Migration.lookup(bundle, :note_api, id),
         {:ok, %{bytes: bytes}} <- mapped_file(bundle, mapping),
         true <- String.valid?(bytes) do
      metadata = mapping.metadata
      parsed = Okf.parse(mapping.path, bytes)
      frontmatter = parsed.frontmatter || %{}

      {:ok,
       %{
         id: id,
         path: mapping.path,
         title: frontmatter["title"] || metadata["title"],
         content: bytes,
         labels: legacy_labels(frontmatter, metadata),
         attachments: Journal.attachments(bundle, id),
         revision: metadata["revision"],
         created_at: metadata["created_at"],
         updated_at: metadata["updated_at"]
       }}
    else
      false -> {:error, :invalid_utf8}
      {:error, _reason} = error -> error
    end
  end

  def list_notes(bundle, params, default_limit) do
    with {:ok, notes} <- matching_notes(bundle, params) do
      limit = integer(params["limit"], default_limit) |> max(0) |> min(1_000)
      offset = max(0, integer(params["offset"], 0))
      {:ok, notes |> Enum.drop(offset) |> Enum.take(limit)}
    end
  end

  def count_notes(bundle, params) do
    with {:ok, notes} <- matching_notes(bundle, params), do: {:ok, length(notes)}
  end

  def semantic_search(bundle, params) do
    query = params["query"]
    label = params["label"] || ""
    limit = params["limit"]

    with true <- is_binary(query) and is_integer(limit) and limit >= 0,
         {:ok, selectors} <- parse_selectors(label),
         {:ok, hits} <- query_external(bundle, query, limit, label) do
      notes =
        bundle
        |> Journal.projected_notes(Enum.map(hits, & &1.path))
        |> Enum.filter(fn {_mapping, file} -> matches_labels?(file, selectors) end)
        |> Map.new(fn {mapping, file} -> {file.path, summary(mapping, file)} end)

      {:ok,
       for(
         %{path: path, score: score} <- hits,
         note = notes[path],
         do: Map.put(note, :score, score)
       )}
    else
      false -> {:error, {:invalid_input, "query and non-negative integer limit are required"}}
      {:error, _reason} = error -> error
    end
  end

  defp query_external(_bundle, _query, 0, _label), do: {:ok, []}

  defp query_external(bundle, query, limit, label) do
    if String.trim(query) == "",
      do: {:ok, []},
      else: ExternalIndex.search(bundle, query, limit, label)
  end

  defp matching_notes(bundle, params) do
    term = params["search"] || params["query"] || ""
    label = params["label"] || ""

    with true <- is_binary(term) and String.valid?(term) and not String.contains?(term, <<0>>),
         {:ok, selectors} <- parse_selectors(label) do
      results =
        for {mapping, file} <- Journal.projected_notes(bundle, nil, term),
            matches_labels?(file, selectors),
            do: summary(mapping, file)

      {:ok, results}
    else
      false -> {:error, {:invalid_input, "search must be text"}}
      {:error, _reason} = error -> error
    end
  end

  defp summary(mapping, file) do
    metadata = mapping.metadata

    %{
      id: metadata["api_id"],
      path: file.path,
      title: file.title || metadata["title"],
      labels: legacy_labels(file.metadata || %{}, metadata),
      revision: metadata["revision"],
      created_at: metadata["created_at"],
      updated_at: metadata["updated_at"]
    }
  end

  defp parse_selectors(label) do
    case LabelSelector.parse(label) do
      {:ok, _selectors} = result -> result
      {:error, message} -> {:error, {:invalid_input, message}}
    end
  end

  defp matches_labels?(file, selectors) do
    labels = ExternalIndex.projected_labels(file.metadata || %{})
    LabelSelector.matches_all?(labels, selectors)
  end

  defp integer(value, _default) when is_integer(value), do: value

  defp integer(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _other -> default
    end
  end

  defp integer(_value, default), do: default

  defp legacy_labels(frontmatter, metadata) do
    labels = frontmatter["x-gsmlg-labels"] || metadata["labels"] || []

    Enum.flat_map(List.wrap(labels), fn
      %{"key" => key, "value" => value}
      when is_binary(key) and (is_binary(value) or is_nil(value)) ->
        [[key, value]]

      _other ->
        []
    end)
  end

  def attachment(bundle, note_id, old_path) do
    with {:ok, mapping} <- Migration.lookup(bundle, :attachment_path, {note_id, old_path}),
         {:ok, file} <- mapped_file(bundle, mapping) do
      {:ok, Map.put(file, :path, mapping.path)}
    end
  end

  defp mapped_file(bundle, %{
         path: path,
         target: %{"backend" => backend, "generation" => generation}
       }) do
    case Files.download(bundle, path) do
      {:ok, %{backend_id: ^backend, bucket_generation: ^generation} = file} -> {:ok, file}
      {:ok, _unrelated} -> {:error, :legacy_mapping_unavailable}
      {:error, _reason} = error -> error
    end
  end

  def send_attachment(conn, %{path: path, content_type: type, bytes: bytes}) do
    filename = path |> Path.basename() |> URI.encode(&URI.char_unreserved?/1)
    type = if is_binary(type), do: String.downcase(type), else: "application/octet-stream"

    {disposition, content_type} =
      if type in @inline_types,
        do: {"inline", type},
        else: {"attachment", "application/octet-stream"}

    conn =
      conn
      |> put_resp_header("content-type", content_type)
      |> put_resp_header("content-disposition", disposition <> "; filename*=UTF-8''" <> filename)
      |> put_resp_header("accept-ranges", "bytes")
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-content-type-options", "nosniff")

    size = byte_size(bytes)

    case ByteRange.parse(get_req_header(conn, "range"), size) do
      :full ->
        send_resp(conn, 200, bytes)

      {:ok, {first, last}} ->
        conn
        |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
        |> send_resp(206, binary_part(bytes, first, last - first + 1))

      :invalid ->
        conn |> put_resp_header("content-range", "bytes */#{size}") |> send_resp(416, "")
    end
  end
end
