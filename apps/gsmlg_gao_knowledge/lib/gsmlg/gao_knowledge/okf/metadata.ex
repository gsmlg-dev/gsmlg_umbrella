defmodule GSMLG.GaoKnowledge.Okf.Metadata do
  @moduledoc false

  @statuses ~w(draft stable deprecated)
  @concept_strings ~w(type title description resource superseded_by computation runtime)a
  @bundle_strings ~w(title description okf_version license)a

  def concept(frontmatter, raw) do
    {strings, string_diagnostics} = strings(frontmatter, @concept_strings)
    status_input = Map.get(frontmatter, "status", Map.get(raw, "status") && :invalid)
    {status, status_diagnostics} = status(status_input)
    {stale_after, stale_diagnostics} = timestamp(raw["stale_after"], ["stale_after"])
    {tags, tag_diagnostics} = items(frontmatter, "tags", &tag/2)
    {sources, source_diagnostics} = items(frontmatter, "sources", &source/2)
    {verified, verification_diagnostics} = items(raw, "verified", &verification/2)
    {generated, generation_diagnostics} = generation(raw["generated"])
    {parameters, parameter_diagnostics} = items(frontmatter, "parameters", &parameter/2)
    {executor, executor_diagnostics} = artifact(frontmatter["executor"], "executor")
    {attester, attester_diagnostics} = artifact(frontmatter["attester"], "attester")

    {usage_window, usage_diagnostics} =
      usage_window(frontmatter["usage_window"], ["usage_window"])

    metadata =
      Map.merge(strings, %{
        status: status,
        stale_after: stale_after,
        tags: tags,
        sources: sources,
        generated: generated,
        verified: verified,
        trust_tier: trust_tier(verified, generated),
        usage_window: usage_window,
        parameters: parameters,
        executor: executor,
        attester: attester
      })

    diagnostics =
      string_diagnostics ++
        status_diagnostics ++
        stale_diagnostics ++
        tag_diagnostics ++
        source_diagnostics ++
        verification_diagnostics ++
        generation_diagnostics ++
        parameter_diagnostics ++ executor_diagnostics ++ attester_diagnostics ++ usage_diagnostics

    {metadata, diagnostics}
  end

  def bundle(frontmatter), do: strings(frontmatter || %{}, @bundle_strings)

  def log(body) do
    case MDEx.parse_document(body) do
      {:ok, %{nodes: nodes}} -> log_dates(nodes)
      {:error, _} -> {%{log_dates: []}, [%{code: :invalid_markdown}]}
    end
  end

  defp log_dates(nodes) do
    {dates, diagnostics} =
      Enum.reduce(nodes, {[], []}, fn
        %MDEx.Heading{level: 2, nodes: nodes, sourcepos: %{start: {line, column}}},
        {dates, diagnostics} ->
          value = Enum.map_join(nodes, &Map.get(&1, :literal, ""))
          location = %{line: line, column: column}

          case date_only(value) do
            {:ok, date} ->
              {[date | dates], log_date_order(date, List.first(dates), location, diagnostics)}

            :error ->
              {dates, [%{code: :invalid_log_date, location: location} | diagnostics]}
          end

        _, acc ->
          acc
      end)

    {%{log_dates: Enum.reverse(dates)}, Enum.reverse(diagnostics)}
  end

  defp log_date_order(_date, nil, _location, diagnostics), do: diagnostics

  defp log_date_order(date, previous, location, diagnostics) do
    if Date.compare(date, previous) == :gt do
      [%{code: :log_date_order, location: location} | diagnostics]
    else
      diagnostics
    end
  end

  defp strings(frontmatter, keys) do
    Enum.reduce(keys, {%{}, []}, fn key, {values, diagnostics} ->
      name = Atom.to_string(key)
      {value, errors} = string(frontmatter[name], [name])
      {Map.put(values, key, value), diagnostics ++ errors}
    end)
  end

  defp string(value, _) when value in [nil, "", []], do: {nil, []}
  defp string(value, _) when is_binary(value), do: {value, []}
  defp string(_, path), do: {nil, [diagnostic(path, "Expected a string")]}

  defp status(value) when value in [nil, "", []], do: {"stable", []}
  defp status(value) when value in @statuses, do: {value, []}

  defp status(value) do
    {value,
     [
       %{
         code: :unknown_status,
         field: ["status"],
         message: "Status is outside the OKF vocabulary"
       }
     ]}
  end

  defp items(frontmatter, key, parse) do
    case frontmatter[key] do
      empty when empty in [nil, "", []] -> {[], []}
      items when is_list(items) -> collect_items(items, key, parse)
      item -> collect_items([item], key, parse)
    end
  end

  defp collect_items(items, key, parse) do
    {entries, diagnostics} =
      items
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {item, index}, {entries, diagnostics} ->
        case parse.(item, [key, index]) do
          {nil, errors} -> {entries, [errors | diagnostics]}
          {entry, errors} -> {[entry | entries], [errors | diagnostics]}
        end
      end)

    {Enum.reverse(entries), diagnostics |> Enum.reverse() |> List.flatten()}
  end

  defp tag(tag, _) when is_binary(tag) and tag != "", do: {tag, []}
  defp tag(_, path), do: {nil, [diagnostic(path, "Expected a non-empty tag string")]}

  defp source(%{"resource" => resource} = entry, path)
       when is_binary(resource) and resource != "" do
    {_, timestamp_diagnostics} = timestamp(entry["last_modified"], path ++ ["last_modified"])
    {_, window_diagnostics} = usage_window(entry["usage_window"], path ++ ["usage_window"])
    {_, author_diagnostics} = optional_actor(entry["author"], path ++ ["author"])
    {_, id_diagnostics} = string(entry["id"], path ++ ["id"])
    {_, title_diagnostics} = string(entry["title"], path ++ ["title"])
    count_diagnostics = count_diagnostics(entry["usage_count"], path ++ ["usage_count"])

    {entry,
     timestamp_diagnostics ++
       window_diagnostics ++
       author_diagnostics ++
       id_diagnostics ++
       title_diagnostics ++ count_diagnostics}
  end

  defp source(_, path), do: {nil, [diagnostic(path, "Expected a source with a resource string")]}

  defp count_diagnostics(value, _) when value in [nil, "", []], do: []
  defp count_diagnostics(value, _) when is_integer(value) and value >= 0, do: []
  defp count_diagnostics(_, path), do: [diagnostic(path, "Expected a non-negative usage count")]

  defp parameter(%{"name" => name, "type" => type} = entry, path)
       when is_binary(name) and name != "" and is_binary(type) and type != "" do
    case entry["required"] do
      value when value in [nil, "", []] -> {Map.put(entry, "required", false), []}
      value when is_boolean(value) -> {entry, []}
      _ -> {entry, [diagnostic(path ++ ["required"], "Expected a boolean")]}
    end
  end

  defp parameter(_, path),
    do: {nil, [diagnostic(path, "Expected a parameter with name and type strings")]}

  defp artifact(value, _) when value in [nil, "", []], do: {nil, []}

  defp artifact(%{"resource" => value} = map, _) when is_binary(value) and value != "",
    do: {map, []}

  defp artifact(_, key),
    do: {nil, [diagnostic([key], "Expected a mapping with a resource string")]}

  defp generation(value) when value in [nil, "", []], do: {nil, []}

  defp generation(%{"by" => actor} = entry) do
    with true <- actor?(actor) do
      {at, diagnostics} = timestamp(entry["at"], ["generated", "at"])
      {%{by: actor, at: at}, diagnostics}
    else
      _ -> {:invalid, [diagnostic(["generated", "by"], "Expected an actor identity")]}
    end
  end

  defp generation(_),
    do: {:invalid, [diagnostic(["generated"], "Expected a mapping with an actor identity")]}

  defp verification(%{"by" => actor, "at" => value}, path) do
    with true <- actor?(actor),
         {:ok, at} <- parse_timestamp(value) do
      {%{by: actor, at: at}, []}
    else
      _ -> invalid_verification(path)
    end
  end

  defp verification(_, path), do: invalid_verification(path)

  defp invalid_verification(path) do
    {nil, [diagnostic(path, "Expected an actor identity and RFC 3339 timestamp")]}
  end

  defp optional_actor(value, _) when value in [nil, "", []], do: {nil, []}

  defp optional_actor(value, path) do
    if actor?(value),
      do: {value, []},
      else: {nil, [diagnostic(path, "Expected an actor identity")]}
  end

  defp actor?(actor) when is_binary(actor) do
    String.valid?(actor) and :binary.match(actor, <<0>>) == :nomatch and
      Regex.match?(~r/\A(?:[^:\s\/]+:.+|[^:\s\/]+\/.+)\z/, actor)
  end

  defp actor?(_), do: false

  defp usage_window(value, _) when value in [nil, "", []], do: {nil, []}

  defp usage_window(entry, path) when is_map(entry) do
    {from, from_diagnostics} = timestamp(entry["from"], path ++ ["from"])
    {to, to_diagnostics} = timestamp(entry["to"], path ++ ["to"])
    {%{from: from, to: to}, from_diagnostics ++ to_diagnostics}
  end

  defp usage_window(_, path), do: {nil, [diagnostic(path, "Expected a from/to mapping")]}

  defp timestamp(value, _) when value in [nil, "", []], do: {nil, []}

  defp timestamp(value, path) do
    case parse_timestamp(value) do
      {:ok, at} ->
        {at, []}

      :error ->
        {:invalid, [diagnostic(path, "Expected an RFC 3339 date or date-time with an offset")]}
    end
  end

  defp parse_timestamp(<<_::binary-size(10)>> = value) do
    case date_only(value) do
      {:ok, date} -> DateTime.new(date, ~T[00:00:00], "Etc/UTC")
      :error -> :error
    end
  end

  defp parse_timestamp(value) when is_binary(value) do
    pattern =
      ~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt][0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:[Zz]|[+-][0-9]{2}:[0-9]{2})\z/

    with true <- Regex.match?(pattern, value),
         {:ok, datetime, _offset} <- DateTime.from_iso8601(String.upcase(value)) do
      {:ok, datetime}
    else
      _ -> :error
    end
  end

  defp parse_timestamp(_), do: :error

  defp date_only(value) do
    with true <- Regex.match?(~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/, value),
         {:ok, _date} = date <- Date.from_iso8601(value) do
      date
    else
      _ -> :error
    end
  end

  defp trust_tier(verified, generated) do
    current = Enum.filter(verified, &current?(&1, generated))

    cond do
      Enum.any?(current, &String.starts_with?(&1.by, "human:")) -> :human_reviewed
      current != [] -> :machine_confirmed
      true -> :unverified
    end
  end

  defp current?(_, nil), do: true
  defp current?(event, %{at: %DateTime{} = change}), do: DateTime.compare(event.at, change) != :lt
  defp current?(_, _), do: false

  defp diagnostic(path, message), do: %{code: :invalid_metadata, field: path, message: message}
end
