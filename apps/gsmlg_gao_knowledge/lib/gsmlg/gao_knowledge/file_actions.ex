defmodule GSMLG.GaoKnowledge.FileActions do
  @moduledoc """
  Finder actions on selected siblings. A selection is fenced by the directory
  snapshot. Copies are create-only, moves delete only the observed source
  after verifying its copy, and failed items are reported independently.
  """
  alias GSMLG.GaoKnowledge.{Archive, Bundle, Files}
  alias GSMLG.Storage.EmbeddedESS

  def run(id, snapshot, [_ | _] = paths, action) do
    with {:ok, bundle} <- Bundle.capture(id),
         {:ok, {generation, _} = revision} <- EmbeddedESS.listing_revision(bundle.backend),
         true <- Files.snapshot(bundle, revision) == snapshot,
         :ok <- validate_selection(bundle, paths),
         {:ok, inventory} <- Files.inventory(bundle, generation),
         {:ok, plan} <- plan(bundle, paths, inventory, action),
         {:ok, selected} <- capture(bundle, plan),
         {:ok, ^revision} <- EmbeddedESS.listing_revision(bundle.backend) do
      {:ok, execute(bundle.backend, selected, action)}
    else
      {:error, _} = error -> error
      _ -> {:error, :directory_changed}
    end
  end

  def run(_, _, _, _), do: {:error, :invalid_selection}

  defp validate_selection(bundle, paths) do
    if Enum.all?(paths, &match?({:ok, _}, Bundle.key(bundle, &1))) and
         length(Enum.uniq(paths)) == length(paths) and
         length(Enum.uniq_by(paths, &Path.dirname/1)) == 1,
       do: :ok,
       else: {:error, :invalid_selection}
  end

  defp plan(bundle, paths, inventory, action) do
    with {:ok, roots} <- targets(paths, action),
         :ok <- validate_targets(bundle, roots, inventory),
         {:ok, items} <- expand(roots, inventory) do
      preflight(bundle, items, inventory)
    end
  end

  defp targets(paths, :delete), do: {:ok, Map.new(paths, &{&1, nil})}

  defp targets([path], {:rename, name}) when is_binary(name) do
    if String.contains?(name, "/") or String.trim(name) == "" do
      {:error, :invalid_path}
    else
      parent = Path.dirname(path)
      {:ok, %{path => if(parent == ".", do: name, else: parent <> "/" <> name)}}
    end
  end

  defp targets(paths, {kind, directory}) when kind in [:copy, :move] and is_binary(directory) do
    prefix = if directory == "", do: "", else: directory <> "/"
    {:ok, Map.new(paths, &{&1, prefix <> Path.basename(&1)})}
  end

  defp targets(_, _), do: {:error, :invalid_selection}

  defp validate_targets(bundle, roots, inventory) do
    Enum.reduce_while(roots, :ok, fn {root, target}, :ok ->
      cond do
        is_nil(target) ->
          {:cont, :ok}

        String.starts_with?(target, root <> "/") ->
          {:halt, {:error, :invalid_path}}

        not match?({:ok, _}, Bundle.key(bundle, target)) ->
          {:halt, {:error, :invalid_path}}

        Enum.any?(inventory, &(&1 == target or String.starts_with?(&1, target <> "/"))) ->
          {:halt, {:error, :destination_exists}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp expand(roots, inventory) do
    # A document and its same-stem supporting folder are independent siblings.
    Enum.reduce_while(roots, {:ok, []}, fn {root, target}, {:ok, acc} ->
      items =
        for path <- inventory, path == root or String.starts_with?(path, root <> "/") do
          suffix = binary_part(path, byte_size(root), byte_size(path) - byte_size(root))
          {path, if(target, do: target <> suffix)}
        end

      if items == [],
        do: {:halt, {:error, :directory_changed}},
        else: {:cont, {:ok, items ++ acc}}
    end)
  end

  defp preflight(bundle, items, inventory) do
    targets = for {_, target} <- items, not is_nil(target), do: target

    cond do
      targets == [] -> {:ok, items}
      not Enum.all?(targets, &match?({:ok, _}, Bundle.key(bundle, &1))) -> {:error, :invalid_path}
      Archive.validate_paths(targets ++ inventory) != :ok -> {:error, :destination_exists}
      true -> {:ok, items}
    end
  end

  defp capture(bundle, plan) do
    Enum.reduce_while(plan, {:ok, []}, fn {source, target}, {:ok, acc} ->
      with {:ok, key} <- Bundle.key(bundle, source),
           {:ok, head} <- EmbeddedESS.head(bundle.backend, key) do
        destination = if target, do: bundle.prefix <> target
        {:cont, {:ok, [{source, head, destination} | acc]}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp execute(backend, selected, action) do
    Enum.reduce(selected, %{changed: 0, failed: []}, fn {path, head, target}, report ->
      case apply_action(backend, head, target, action) do
        :ok ->
          %{report | changed: report.changed + 1}

        {:error, reason} ->
          failure = %{path: path, reason: reason}
          %{report | failed: [failure | report.failed]}
      end
    end)
  end

  defp apply_action(backend, head, nil, :delete), do: EmbeddedESS.delete(backend, head)

  defp apply_action(backend, head, target, action) do
    with :ok <- EmbeddedESS.copy(backend, head, target),
         {:ok, copied} <- EmbeddedESS.head(backend, target),
         true <- same_content?(head, copied) do
      if match?({:copy, _}, action), do: :ok, else: EmbeddedESS.delete(backend, head)
    else
      false -> {:error, :copy_mismatch}
      {:error, _} = error -> error
    end
  end

  defp same_content?(left, right) do
    keys = [:bucket_generation, :digest, :size, :metadata, :content_type, :attributes]
    Map.take(left, keys) == Map.take(right, keys)
  end
end
