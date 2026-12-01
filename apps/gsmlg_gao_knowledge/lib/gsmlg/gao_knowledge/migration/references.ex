defmodule GSMLG.GaoKnowledge.Migration.References do
  @moduledoc false

  @note_routes ["/api/gao_notes/", "/api/notes/"]
  @attachment_routes ["/api/gao_notes/", "/api/notes/", "/gao_notes/", "/gao_notes/notes/"]
  @destination ~S{(?:<([^>\r\n]*)>|((?:\\.|[^\s()<>\\]|(?<balanced>\((?:\\.|[^()\\\s<>]|(?&balanced))*\)))+))}
  @inline Regex.compile!(~S{\]\([\s]*} <> @destination)
  @definition Regex.compile!(
                ~S"(?m)^[ \t]*(?:>[ \t]*|(?:[-+*]|[0-9]{1,9}[.)])[ \t]+)*\[(?:\\.|[^\]\\\r\n])+\]:[ \t]*(?:\r?\n[ \t]*(?:>[ \t]*)*)?" <>
                  @destination
              )
  @html_tags ~r/<!--.*?-->(*SKIP)(*F)|<(?:script|style|pre)\b[^>]*>.*?<\/(?:script|style|pre)>(*SKIP)(*F)|<(?:a|img|source|video|audio|object|iframe|embed|track)\b(?:[^"'<>]|"[^"]*"|'[^']*')*>/is
  @html_attribute ~r/\s+([^\s=\/>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?/u
  @url_attributes ~w(href src poster data)

  def routes(assets, note_paths) do
    note_routes =
      for {id, {:ok, path}} <- note_paths, prefix <- @note_routes, into: %{} do
        {prefix <> id, path}
      end

    note_routes =
      Enum.reduce(note_paths, note_routes, fn
        {id, {:ok, path}}, acc ->
          acc
          |> Map.put("/gao_notes/notes/#{id}/show", path)
          |> Map.put("/api/notes/#{id}/raw", path)

        _note, acc ->
          acc
      end)

    Enum.reduce(assets, note_routes, fn
      %{path: path, metadata: metadata}, acc when is_binary(path) ->
        note_id = metadata["note_id"]
        original = String.replace_prefix(metadata["original_path"], "./", "")

        acc
        |> Map.put({note_id, original}, path)
        |> put_absolute_routes(metadata, path)

      _asset, acc ->
        acc
    end)
  end

  defp put_absolute_routes(routes, metadata, target) do
    Enum.reduce(attachment_routes(metadata), routes, &Map.put(&2, &1, target))
  end

  def attachment_routes(metadata) do
    paths = attachment_routes(metadata["note_id"], metadata["original_path"])

    case metadata["storage_file_id"] do
      id when is_binary(id) and id != "" -> paths ++ ["/files/" <> id]
      _ -> paths
    end
  end

  def attachment_routes(note_id, original) when is_binary(original) do
    original = String.replace_prefix(original, "./", "")
    Enum.map(@attachment_routes, &(&1 <> note_id <> "/attachments/" <> original))
  end

  def attachment_routes(_note_id, _original), do: []

  def absolute_destinations(body) when is_binary(body) do
    case inspect_source(body) do
      {:ok, %{links: links, html_urls: html}} ->
        for %{url: "/" <> _ = url} <- links ++ html,
            [path | _] = String.split(url, ~r/[?#]/, parts: 2),
            not String.starts_with?(path, "//"),
            not Regex.match?(~r/%(?![0-9a-fA-F]{2})/, path),
            do: URI.decode(path)

      {:error, _reason} ->
        []
    end
  end

  def absolute_destinations(_body), do: []

  def rewrite(body, note_id, path, routes) do
    with {:ok, original} <- inspect_source(body),
         resolve <- &resolve(&1, note_id, path, routes),
         changes <- changes(body, original, resolve),
         {:ok, converted} <- apply_changes(body, changes),
         {:ok, actual} <- inspect_source(converted),
         :ok <- verify_destinations(original, actual, resolve) do
      unknown =
        original.links
        |> Enum.map(& &1.url)
        |> Kernel.++(Enum.map(original.html_urls, & &1.url))
        |> Enum.filter(&(resolve.(&1) == :unresolved))
        |> Enum.uniq()

      rewrites =
        Enum.map(changes, fn {offset, size, replacement} ->
          %{"from" => binary_part(body, offset, size), "to" => replacement}
        end)

      {:ok, converted, rewrites, unknown}
    else
      _ -> {:error, "unverifiable_reference_rewrite"}
    end
  end

  defp inspect_source(body) do
    offsets =
      body
      |> :binary.split("\n", [:global])
      |> Enum.scan(0, fn line, offset -> offset + byte_size(line) + 1 end)
      |> then(&List.to_tuple([0 | &1]))

    case MDEx.parse_document(body) do
      {:ok, document} ->
        nodes = descendants(document.nodes)

        links = Enum.filter(nodes, &match?(%module{} when module in [MDEx.Link, MDEx.Image], &1))

        code =
          for %module{sourcepos: position} <- nodes, module in [MDEx.CodeBlock, MDEx.Code] do
            span(position, offsets, body)
          end

        html =
          for %module{sourcepos: position} <- nodes,
              module in [MDEx.HtmlBlock, MDEx.HtmlInline] do
            span(position, offsets, body)
          end

        text = for %MDEx.Text{sourcepos: position} <- nodes, do: span(position, offsets, body)
        html_urls = Enum.flat_map(html, &html_urls(body, &1))

        {:ok,
         %{
           links: links,
           code: code,
           html: html,
           text: text,
           html_urls: html_urls,
           offsets: offsets
         }}

      {:error, _reason} = error ->
        error
    end
  end

  defp descendants(nodes), do: Enum.flat_map(nodes, &[&1 | descendants(Map.get(&1, :nodes, []))])

  defp span(%{start: {row, start_col}, end: {last, end_col}}, offsets, body)
       when row > 0 and last < tuple_size(offsets) and start_col > 0 do
    start = elem(offsets, row - 1) + start_col - 1
    finish = min(elem(offsets, last - 1) + end_col, byte_size(body))
    {min(start, finish), finish}
  end

  defp span(_position, _offsets, _body), do: {0, 0}

  defp changes(body, surface, resolve) do
    inline =
      Enum.flat_map(surface.links, fn link ->
        {start, finish} = span(link.sourcepos, surface.offsets, body)
        source = binary_part(body, start, finish - start)

        Regex.scan(@inline, source, return: :index)
        |> Enum.filter(&inline_match?(source, &1, link))
        |> Enum.map(&capture(&1, source, start))
        |> Enum.filter(fn url -> decode_inline(url.url) == link.url end)
        |> Enum.take(-1)
      end)

    definitions =
      @definition
      |> Regex.scan(body, return: :index)
      |> Enum.map(&capture(&1, body, 0))
      |> Enum.reject(fn url ->
        Enum.any?(surface.code ++ surface.html ++ surface.text, fn {start, finish} ->
          url.offset >= start and url.offset < finish
        end)
      end)
      |> Enum.map(&%{&1 | url: decode_inline(&1.url)})
      |> Enum.filter(fn url -> Enum.any?(surface.links, &(&1.url == url.url)) end)

    inline = Enum.map(inline, &%{&1 | url: decode_inline(&1.url)})

    for url <- inline ++ definitions ++ surface.html_urls,
        {:mapped, replacement} <- [resolve.(url.url)],
        binary_part(body, url.offset, url.size) != replacement do
      {url.offset, url.size, replacement}
    end
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A label or title can itself contain `](`. Parsing the candidate tail
  # identifies the destination belonging to this exact link and its title.
  defp inline_match?(source, [{offset, _size} | _captures], link) do
    tail = binary_part(source, offset, byte_size(source) - offset)

    case MDEx.parse_document("[migration" <> tail) do
      {:ok, %{nodes: [%MDEx.Paragraph{nodes: [%MDEx.Link{url: url, title: title}]}]}} ->
        url == link.url and title == link.title

      _ ->
        false
    end
  end

  defp capture([_full, {-1, 0}, bare | _rest], source, base), do: url_span(bare, source, base)
  defp capture([_full, enclosed | _rest], source, base), do: url_span(enclosed, source, base)

  defp url_span({offset, size}, source, base),
    do: %{offset: base + offset, size: size, url: binary_part(source, offset, size)}

  defp decode_inline(raw) do
    case MDEx.parse_document("[x](<" <> raw <> ">)") do
      {:ok, %{nodes: [%{nodes: [%MDEx.Link{url: url}]}]}} -> url
      _ -> raw
    end
  end

  defp html_urls(body, {start, finish}) do
    source = binary_part(body, start, finish - start)

    @html_tags
    |> Regex.scan(source, return: :index)
    |> Enum.flat_map(fn [{offset, size}] ->
      tag = binary_part(source, offset, size)

      @html_attribute
      |> Regex.scan(tag, return: :index)
      |> Enum.flat_map(fn [_full, {name_at, name_size} | slots] ->
        name = tag |> binary_part(name_at, name_size) |> String.downcase()

        with true <- name in @url_attributes,
             {_, _} = value <- Enum.find(slots, fn {index, _size} -> index >= 0 end) do
          span = url_span(value, tag, start + offset)
          [%{span | url: decode_inline(span.url)}]
        else
          _ -> []
        end
      end)
    end)
  end

  def resolve(url, note_id, document_path, routes) do
    [path | suffix] = String.split(url, ~r/[?#]/, parts: 2)

    suffix =
      if suffix == [],
        do: "",
        else: binary_part(url, byte_size(path), byte_size(url) - byte_size(path))

    cond do
      path == "" or String.starts_with?(path, "//") or
          Regex.match?(~r/\A[a-zA-Z][a-zA-Z0-9+.-]*:/, path) ->
        :external

      Regex.match?(~r/%(?![0-9a-fA-F]{2})/, path) ->
        :unresolved

      true ->
        exact = URI.decode(path)

        target =
          Map.get(routes, exact) ||
            Map.get(routes, {note_id, String.replace_prefix(exact, "./", "")})

        mapped(target, document_path, suffix)
    end
  end

  defp mapped(nil, _source, _suffix), do: :unresolved

  defp mapped(target, source, suffix) do
    directory = Path.dirname(source)
    prefix = if directory == ".", do: "", else: directory <> "/"

    destination =
      if String.starts_with?(target, prefix),
        do: "./" <> String.replace_prefix(target, prefix, ""),
        else: "/" <> target

    {:mapped, URI.encode(destination, &(&1 == ?/ or URI.char_unreserved?(&1))) <> suffix}
  end

  defp apply_changes(source, changes) do
    Enum.reduce_while(changes, {:ok, 0, []}, fn
      {offset, size, replacement}, {:ok, previous, acc} when offset >= previous ->
        fragment = binary_part(source, previous, offset - previous)
        {:cont, {:ok, offset + size, [replacement, fragment | acc]}}

      _overlap, _state ->
        {:halt, {:error, :overlap}}
    end)
    |> case do
      {:ok, offset, acc} ->
        ending = binary_part(source, offset, byte_size(source) - offset)
        {:ok, IO.iodata_to_binary(Enum.reverse([ending | acc]))}

      error ->
        error
    end
  end

  defp verify_destinations(original, actual, resolve) do
    wanted_links = Enum.map(original.links, &replacement(&1.url, resolve))
    wanted_html = Enum.map(original.html_urls, &replacement(&1.url, resolve))

    if Enum.map(actual.links, & &1.url) == wanted_links and
         Enum.map(actual.html_urls, & &1.url) == wanted_html,
       do: :ok,
       else: {:error, :unverified_destinations}
  end

  defp replacement(url, resolve) do
    case resolve.(url) do
      {:mapped, replacement} -> replacement
      _ -> url
    end
  end
end
