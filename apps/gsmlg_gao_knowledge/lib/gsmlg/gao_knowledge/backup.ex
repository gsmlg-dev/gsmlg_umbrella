defmodule GSMLG.GaoKnowledge.Backup do
  @moduledoc """
  Verified S3 snapshots of current visible OKF files. The manifest is the
  publication point. A failed attempt can leave reusable immutable blocks.
  Restores preflight every block and never overwrite or delete an object.
  """

  alias GSMLG.GaoKnowledge.{Bundle, Files}
  alias GSMLG.GaoKnowledge.Backup.{Blocks, Manifest}
  alias GSMLG.Storage.{BackupStore, EmbeddedESS}

  def target, do: BackupStore.open(Bundle.settings())
  def list(store), do: BackupStore.list(store)

  def export(id, store, progress \\ fn _, _ -> :ok end) do
    with :ok <- separate_bucket(store),
         {:ok, bundle} <- Bundle.capture(id),
         {:ok, {generation, _} = revision} <- EmbeddedESS.listing_revision(bundle.backend),
         {:ok, paths} <- Files.inventory(bundle, generation),
         {:ok, files} <-
           collect_with_progress(
             Enum.sort(paths),
             progress,
             &export_file(bundle, &1, generation, store)
           ),
         time = DateTime.to_iso8601(DateTime.utc_now()),
         {:ok, bytes} <- Manifest.encode(id, files, time),
         :ok <- unchanged(bundle, revision, :source_changed),
         {:ok, digest} <- BackupStore.put_manifest(store, bytes) do
      {:ok, report(id, files, digest, time)}
    end
  end

  def verify(store, id, progress \\ fn _, _ -> :ok end) do
    with {:ok, data} <- verified_manifest(store, id, progress) do
      {:ok, report(data["bundle"], data["files"], id, data["created_at"])}
    end
  end

  def restore(destination, store, id) do
    with :ok <- separate_bucket(store),
         {:ok, bundle} <- Bundle.capture(destination),
         {:ok, {generation, _} = revision} <- EmbeddedESS.listing_revision(bundle.backend),
         {:ok, %{"files" => files, "created_at" => time}} <- verified_manifest(store, id),
         {:ok, missing} <- compare_destination(bundle, generation, files),
         :ok <- unchanged(bundle, revision, :destination_changed),
         {:ok, _} <- collect(missing, &restore_file(bundle, generation, &1, store)),
         {:ok, {^generation, _} = restored} <- EmbeddedESS.listing_revision(bundle.backend),
         {:ok, []} <- compare_destination(bundle, generation, files),
         :ok <- unchanged(bundle, restored, :destination_changed) do
      {:ok,
       Map.merge(report(destination, files, id, time), %{
         written: length(missing),
         reused: length(files) - length(missing)
       })}
    else
      {:ok, _} -> {:error, :destination_changed}
      {:error, _} = error -> error
    end
  end

  defp separate_bucket(store) do
    if Enum.any?(Bundle.configured(), &(&1.bucket == store.bucket)),
      do: {:error, :backup_bucket_conflict},
      else: :ok
  end

  defp collect_with_progress(items, progress, fun) do
    total = length(items)
    progress.(0, total)

    items
    |> Enum.with_index(1)
    |> collect(fn {item, index} ->
      result = fun.(item)
      if result == :ok or match?({:ok, _}, result), do: progress.(index, total)
      result
    end)
  end

  defp export_file(bundle, path, generation, store) do
    with {:ok, key} <- Bundle.key(bundle, path),
         {:ok, %{bucket_generation: ^generation} = head} <- EmbeddedESS.head(bundle.backend, key),
         {:ok, blocks} <- Blocks.export(bundle.backend, head, store) do
      {:ok, Map.put(Manifest.entry(head, path), "blocks", blocks)}
    else
      {:ok, _} -> {:error, :source_changed}
      {:error, :not_found} -> {:error, :source_changed}
      {:error, _} = error -> error
    end
  end

  defp verified_manifest(store, id, progress \\ fn _, _ -> :ok end) do
    with {:ok, bytes} <- BackupStore.get(store, :manifest, id),
         {:ok, manifest} <- Manifest.decode(bytes),
         {:ok, _} <- collect_with_progress(manifest["files"], progress, &Blocks.verify(store, &1)) do
      {:ok, manifest}
    end
  end

  defp compare_destination(bundle, generation, files) do
    with {:ok, current} <- Files.inventory(bundle, generation),
         true <- MapSet.subset?(MapSet.new(current), MapSet.new(files, & &1["path"])),
         {:ok, states} <- collect(files, &check_file(bundle, generation, &1)) do
      {:ok, states}
    else
      false -> {:error, :destination_conflict}
      {:error, _} = error -> error
    end
  end

  defp check_file(bundle, generation, file) do
    with {:ok, key} <- Bundle.key(bundle, file["path"]) do
      case EmbeddedESS.head(bundle.backend, key) do
        {:error, :not_found} ->
          {:ok, file}

        {:ok, %{bucket_generation: ^generation} = head} ->
          if Manifest.entry(head, file["path"]) == Map.delete(file, "blocks"),
            do: Blocks.verify_local(bundle.backend, head),
            else: {:error, :destination_conflict}

        {:ok, _} ->
          {:error, :destination_changed}

        {:error, _} = error ->
          error
      end
    end
  end

  defp restore_file(bundle, generation, file, store) do
    with {:ok, key} <- Bundle.key(bundle, file["path"]) do
      EmbeddedESS.create_from_reader(
        bundle.backend,
        generation,
        key,
        Manifest.properties(file),
        &Blocks.read/1,
        Blocks.reader(store, file)
      )
    end
  end

  defp unchanged(bundle, revision, reason) do
    case EmbeddedESS.listing_revision(bundle.backend) do
      {:ok, ^revision} -> :ok
      {:ok, _} -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  defp collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        :ok -> {:cont, {:ok, acc}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp report(bundle, files, id, time),
    do: %{
      id: id,
      bundle: bundle,
      created_at: time,
      files: length(files),
      bytes: Enum.sum_by(files, & &1["size"])
    }
end
