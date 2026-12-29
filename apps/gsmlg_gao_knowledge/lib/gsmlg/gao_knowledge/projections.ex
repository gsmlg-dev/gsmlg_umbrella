defmodule GSMLG.GaoKnowledge.Projections do
  @moduledoc "Rebuildable file, text search and link projections from the current ESS heads."

  import Ecto.Query

  alias GSMLG.GaoKnowledge.{Bundle, ExternalIndex, Links, Okf}
  alias GSMLG.GaoKnowledge.Path, as: KnowledgePath
  alias GSMLG.GaoKnowledge.State.{File, Link, Scan}
  alias GSMLG.GaoKnowledge.Sync.Journal
  alias GSMLG.Repo
  alias GSMLG.Storage.EmbeddedESS

  @projection_limit 4_194_304
  @projection_version 1
  @link_batch_size 1_000

  def file(bundle, path) do
    case Bundle.backend_identity(bundle) do
      nil ->
        nil

      id ->
        Repo.one(
          from(file in File,
            where: not file.deleted and file.bundle == ^bundle and file.backend_id == ^id,
            where: fragment("? COLLATE \"C\" = ? COLLATE \"C\"", file.path, ^path)
          )
        )
    end
  end

  def titles(_bundle, []), do: %{}

  def titles(bundle, paths) do
    backend_id = Bundle.backend_identity(bundle)

    from(f in File,
      where: f.bundle == ^bundle and f.backend_id == ^backend_id and not f.deleted,
      where: f.path in ^paths and not is_nil(f.title),
      select: {f.path, f.title}
    )
    |> Repo.all()
    |> Map.new()
  end

  def links(%File{} = file) do
    case {file(file.bundle, file.path), Repo.get(Scan, file.bundle)} do
      {%File{revision: revision, bucket_generation: generation}, scan}
      when revision == file.revision and generation == file.bucket_generation ->
        references =
          Repo.all(
            from(link in Link,
              where: link.file_id == ^file.id and link.revision == ^file.revision,
              order_by: [asc: link.position],
              select: link.reference
            )
          )

        resolve_links(file, references, scan)

      _ ->
        []
    end
  end

  def search(bundle, term, limit \\ 50)

  def search(bundle, term, limit)
      when is_binary(term) and byte_size(term) in 1..1_024 and is_integer(limit) and
             limit in 1..100 do
    with {:ok, query} <- search_query(bundle, term, "", "") do
      {:ok, search_rows(query, limit, 0)}
    end
  end

  def search(_bundle, _term, _limit), do: {:error, :invalid_query}

  def search_page(bundle, %{term: term, type: type, tag: tag}, page, size)
      when is_integer(page) and page >= 1 and size in [10, 25, 50, 100, 200] do
    with {:ok, query} <- search_query(bundle, term, type, tag) do
      total = Repo.aggregate(query, :count)
      current = min(page, max(1, div(total + size - 1, size)))
      rows = search_rows(query, size, (current - 1) * size)
      {:ok, %{total: total, page: current, results: rows}}
    end
  end

  def search_page(_, _, _, _), do: {:error, :invalid_query}

  @doc "Suggest OKF tags and migrated label names without listing arbitrary label values."
  def tag_names(bundle) do
    case Bundle.backend_identity(bundle) do
      nil ->
        []

      backend_id ->
        bundle
        |> searchable_files(backend_id)
        |> select(
          [f],
          fragment(
            """
            jsonb_array_elements(
              jsonb_path_query_array(?, '$.tags[*]') ||
              jsonb_path_query_array(?, '$."x-gsmlg-labels"[*].key')
            )
            """,
            f.metadata,
            f.metadata
          )
        )
        |> distinct(true)
        |> Repo.all()
        |> Enum.filter(&(valid_filter?(&1) and &1 != ""))
        |> Enum.sort()
    end
  end

  defp searchable_files(bundle, backend_id) do
    from(f in File,
      where: f.bundle == ^bundle and f.backend_id == ^backend_id and not f.deleted,
      where: f.kind in ["concept", "markdown"]
    )
  end

  defp search_query(bundle, term, type, tag) do
    with true <- Enum.all?([term, type, tag], &valid_filter?/1),
         true <- term != "" or type != "" or tag != "",
         backend_id when is_binary(backend_id) <- Bundle.backend_identity(bundle) do
      query =
        searchable_files(bundle, backend_id)
        |> filter_text(term)
        |> filter_type(type)
        |> filter_tag(tag)

      {:ok, query}
    else
      nil -> {:error, :forbidden}
      false -> {:error, :invalid_query}
    end
  end

  defp valid_filter?(value) do
    is_binary(value) and byte_size(value) <= 1_024 and String.valid?(value) and
      not String.contains?(value, <<0>>)
  end

  defp filter_text(query, ""), do: query

  defp filter_text(query, term) do
    pattern = "%" <> escape(term) <> "%"

    where(
      query,
      [f],
      ilike(f.path, ^pattern) or ilike(f.title, ^pattern) or ilike(f.body, ^pattern)
    )
  end

  defp filter_type(query, ""), do: query
  defp filter_type(query, type), do: where(query, [f], f.metadata["type"] == ^type)

  defp filter_tag(query, ""), do: query

  defp filter_tag(query, tag) do
    tags = %{"tags" => [tag]}
    label_name = %{"x-gsmlg-labels" => [%{"key" => tag}]}
    label_value = %{"x-gsmlg-labels" => [%{"value" => tag}]}

    where(
      query,
      [f],
      f.metadata["tags"] == ^tag or
        fragment("? @> ?", f.metadata, type(^tags, :map)) or
        fragment("? @> ?", f.metadata, type(^label_name, :map)) or
        fragment("? @> ?", f.metadata, type(^label_value, :map))
    )
  end

  defp search_rows(query, size, start) do
    Repo.all(
      from(f in query,
        select: %{path: f.path, title: f.title, kind: f.kind, revision: f.revision},
        order_by: [asc: f.path, asc: f.id],
        limit: ^size,
        offset: ^start
      )
    )
  end

  def observe(bundle, key, generation, scan_id, mode),
    do: observe(bundle, key, generation, scan_id, mode, %{})

  def scan_profile, do: {@projection_version, ExternalIndex.active_profile()}

  # The caller holds the scan row lock for this page. Read only identities
  # for reusable projections and mark them seen in one statement. Bootstrap
  # still visits every row to seed the sync journal, even after an upgrade.
  def observe_keys(bundle, keys, generation, scan_id, mode) do
    known = if mode == :listing, do: reusable_files(bundle.id, keys), else: %{}

    keys
    |> Enum.reduce_while({[], []}, fn key, {events, seen} = acc ->
      case observe(bundle, key, generation, scan_id, mode, known) do
        :ok -> {:cont, acc}
        {:seen, id} -> {:cont, {events, [id | seen]}}
        {:ok, event} -> {:cont, {[event | events], seen}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:error, _} = error ->
        error

      {events, seen} ->
        if seen != [] do
          Repo.update_all(from(f in File, where: f.id in ^seen), set: [seen_in: scan_id])
        end

        Journal.record_many(bundle, Enum.reverse(events))
    end
  end

  defp reusable_files(bundle, keys) do
    from(f in File,
      where: f.bundle == ^bundle and f.object_key in ^keys and not f.deleted,
      where: f.projection_version == @projection_version,
      select: {f.object_key, {f.revision, f.id}}
    )
    |> ExternalIndex.with_current_index()
    |> Repo.all()
    |> Map.new()
  end

  defp observe(bundle, key, generation, scan_id, mode, known) do
    with {:ok, path} <- Bundle.relative_path(bundle, key) do
      if match?({:ok, _}, KnowledgePath.validate(path)) and KnowledgePath.excluded?(path) do
        :ok
      else
        observe_visible(bundle, path, key, generation, scan_id, mode, known)
      end
    end
  end

  def absence_candidates(bundle, scan_id, limit) do
    Repo.all(
      from(file in File,
        where: file.bundle == ^bundle and not file.deleted,
        where: is_nil(file.seen_in) or file.seen_in != ^scan_id,
        order_by: [asc: file.id],
        limit: ^limit,
        select: file.object_key
      )
    )
  end

  def clear(bundle) do
    Journal.clear(bundle)
    Repo.delete_all(from(file in File, where: file.bundle == ^bundle))
  end

  defp observe_visible(bundle, path, key, generation, scan_id, mode, known) do
    case EmbeddedESS.head(bundle.backend, key) do
      {:ok, %{bucket_generation: ^generation} = head} ->
        revision = Bundle.revision(head) |> Bundle.identity()

        case known[key] do
          {^revision, id} -> {:seen, id}
          _ -> record_head(bundle, path, key, head, scan_id, mode, revision)
        end

      {:ok, _} ->
        {:error, :generation_changed}

      {:error, :not_found} when mode in [:listing, :bootstrap] ->
        :ok

      {:error, :not_found} ->
        with {:ok, stamp} <- EmbeddedESS.deletion_revision(bundle.backend, key, generation) do
          tombstone(bundle.id, key, scan_id)

          if match?({:ok, _}, KnowledgePath.validate(path)) do
            observation(path, %{
              key: key,
              backend_id: bundle.backend.backend_id,
              bucket_generation: generation,
              head_revision: stamp
            })
          else
            :ok
          end
        end

      {:error, _} = error ->
        error
    end
  end

  defp record_head(bundle, path, key, head, scan_id, mode, revision) do
    case Repo.get_by(File, bundle: bundle.id, object_key: key) do
      %{revision: ^revision, deleted: false, projection_version: @projection_version} = file ->
        file |> Ecto.Changeset.change(seen_in: scan_id || file.seen_in) |> Repo.update!()
        ExternalIndex.enqueue(file, head)
        # Seed the journal for installations with existing, up-to-date projections.
        if mode == :bootstrap, do: observation(file.path, head), else: :ok

      file ->
        with {:ok, attrs, links} <- project(bundle, path, head) do
          publish(file, bundle, key, revision, scan_id, head, attrs, links)
        end
    end
  end

  defp project(bundle, path, head) do
    with {:ok, ^path} <- KnowledgePath.validate(path) do
      project_valid(bundle, path, KnowledgePath.format(path), head)
    else
      _ -> {:ok, %{kind: "unsupported", diagnostics: [%{code: :unsupported_path}]}, []}
    end
  end

  defp project_valid(_bundle, path, :asset, _head), do: {:ok, %{kind: "asset", path: path}, []}

  defp project_valid(_bundle, path, kind, %{size: size}) when size > @projection_limit do
    {:ok, %{kind: Atom.to_string(kind), path: path, diagnostics: [%{code: :projection_limit}]},
     []}
  end

  defp project_valid(bundle, path, _kind, head) do
    revision = Bundle.revision(head)

    with {:ok, file} <- EmbeddedESS.read(bundle.backend, head.key, revision, @projection_limit) do
      parsed = Okf.parse(path, file.bytes)
      links = Links.project(parsed)

      {:ok,
       %{
         kind: Atom.to_string(parsed.kind),
         path: path,
         title: safe_text(parsed.metadata[:title]),
         metadata: parsed.frontmatter_projection,
         body: parsed.body_projection,
         diagnostics: parsed.diagnostics
       }, links}
    end
  end

  defp publish(file, bundle, key, revision, scan_id, head, attrs, links) do
    values = %{
      bundle: bundle.id,
      backend_id: head.backend_id,
      bucket_generation: head.bucket_generation,
      object_key: key,
      revision: revision,
      projection_version: @projection_version,
      seen_in: scan_id,
      deleted: false,
      size: head.size,
      digest: head.digest,
      mime: safe_text(head.content_type),
      diagnostics: [],
      path: nil,
      title: nil,
      body: nil,
      metadata: nil
    }

    file =
      (file || %File{})
      |> Ecto.Changeset.change(Map.merge(values, attrs))
      |> Repo.insert_or_update!()

    Repo.delete_all(from(link in Link, where: link.file_id == ^file.id))

    # Each link binds five parameters. Keep each statement below PostgreSQL's
    # 65,535 parameter limit while retaining the caller's page transaction.
    links
    |> Stream.with_index(fn link, position ->
      %{
        file_id: file.id,
        revision: revision,
        position: position,
        target_path: link.target_path,
        reference: link
      }
    end)
    |> Stream.chunk_every(@link_batch_size)
    |> Enum.each(&Repo.insert_all(Link, &1))

    ExternalIndex.enqueue(file, head)
    observation(file.path, head)
  end

  defp observation(nil, _head), do: :ok
  defp observation(path, head), do: {:ok, {path, head}}

  defp tombstone(bundle, key, scan_id) do
    case Repo.get_by(File, bundle: bundle, object_key: key) do
      %File{deleted: false} = file ->
        file
        |> Ecto.Changeset.change(
          deleted: true,
          seen_in: scan_id,
          title: nil,
          metadata: nil,
          body: nil,
          diagnostics: []
        )
        |> Repo.update!()

        Repo.delete_all(from(link in Link, where: link.file_id == ^file.id))
        ExternalIndex.clear(file.id)

      _ ->
        :ok
    end

    :ok
  end

  defp resolve_links(file, references, scan) do
    identity = Bundle.identity({file.backend_id, file.bucket_generation})
    current? = scan != nil and scan.identity == identity

    complete? =
      current? and scan.phase == "idle" and scan.completed_at != nil and scan.error == nil

    witnesses = if current?, do: reference_inventory(file, references), else: %{}
    inventory = Links.inventory_index(witnesses)
    source = %Okf{path: file.path, kind: file_kind(file.kind), raw: ""}

    Enum.map(references, fn reference ->
      case reference do
        %{"target_path" => path} when is_binary(path) ->
          candidate = %{
            origin: reference_origin(reference["origin"]),
            target_path: path,
            directory?: reference["directory?"] == true,
            inventory_only?: reference["inventory_only?"] == true
          }

          classified = Links.classify(source, candidate, inventory, complete?)

          Map.merge(reference, %{
            "kind" => Atom.to_string(classified.kind),
            "diagnostic" => optional_atom(classified.diagnostic),
            "directory?" => classified.directory?,
            "target_kind" => optional_atom(classified.target_kind)
          })

        _ ->
          reference
      end
    end)
  end

  # One matching descendant per destination proves a directory exists. The
  # bounded result avoids loading every object in a linked subtree or bundle.
  defp reference_inventory(file, references) do
    paths =
      references |> Enum.map(& &1["target_path"]) |> Enum.filter(&is_binary/1) |> Enum.uniq()

    result =
      Repo.query!(
        """
        SELECT observed.path, observed.kind
        FROM unnest($1::text[]) AS target(path)
        CROSS JOIN LATERAL (
          SELECT path, kind FROM gao_knowledge_files
          WHERE bundle = $2 AND backend_id = $3 AND bucket_generation = $4
            AND NOT deleted AND kind NOT IN ('excluded', 'unsupported')
            AND (path COLLATE "C" = target.path COLLATE "C"
              OR left(path, length(target.path) + 1) COLLATE "C" = (target.path || '/') COLLATE "C")
          ORDER BY (path COLLATE "C" = target.path COLLATE "C") DESC, path COLLATE "C"
          LIMIT 1
        ) AS observed
        """,
        [paths, file.bundle, file.backend_id, file.bucket_generation]
      )

    Map.new(result.rows, fn [path, kind] -> {path, file_kind(kind)} end)
  end

  defp file_kind("concept"), do: :concept
  defp file_kind("markdown"), do: :markdown
  defp file_kind("index"), do: :index
  defp file_kind("log"), do: :log
  defp file_kind("asset"), do: :asset
  defp file_kind(_), do: :unsupported

  defp reference_origin("image"), do: :image
  defp reference_origin("markdown"), do: :markdown
  defp reference_origin(origin), do: origin

  defp optional_atom(nil), do: nil
  defp optional_atom(value), do: Atom.to_string(value)

  defp safe_text(value) when is_binary(value) do
    if String.valid?(value) and not String.contains?(value, <<0>>), do: value
  end

  defp safe_text(_), do: nil

  defp escape(text), do: String.replace(text, ["\\", "%", "_"], &("\\" <> &1))
end
