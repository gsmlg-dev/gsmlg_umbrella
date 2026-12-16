defmodule GSMLG.GaoKnowledge.Operator do
  @moduledoc "Release-callable namespace, S3 backup, archive and projection commands."

  alias ExStorageService.Metadata.FilesystemNamespace
  alias GSMLG.GaoKnowledge.{Backup, Bundle, Files, Reconciler}

  def run(["status"]) do
    {:ok, Map.new(Bundle.configured(), &{&1.id, Reconciler.status(&1.id)})}
  end

  def run(["status", bundle]), do: {:ok, Reconciler.status(bundle)}
  def run(["scan", bundle]), do: Reconciler.step(bundle, force: true)
  def run(["rebuild", bundle]), do: Reconciler.rebuild(bundle)

  def run(["namespace-status", bundle]),
    do: namespace(bundle, &FilesystemNamespace.status/1)

  def run(["namespace-validate", bundle]),
    do: namespace(bundle, &FilesystemNamespace.validate/1)

  def run(["namespace-enable", bundle]),
    do: namespace(bundle, &FilesystemNamespace.enable/1)

  def run(["backup", bundle]) do
    with {:ok, store} <- Backup.target(), do: Backup.export(bundle, store)
  end

  def run(["backup-list"]) do
    with {:ok, store} <- Backup.target(), do: Backup.list(store)
  end

  def run(["backup-verify", id]) do
    with {:ok, store} <- Backup.target(), do: Backup.verify(store, id)
  end

  def run(["backup-restore", bundle, id]) do
    with {:ok, store} <- Backup.target(), do: Backup.restore(bundle, store, id)
  end

  def run(["export", bundle, file]) do
    with {:ok, bytes} <- Files.export_quiesced(bundle),
         :ok <- File.write(file, bytes, [:binary, :exclusive]) do
      {:ok, %{path: file, bytes: byte_size(bytes)}}
    end
  end

  def run(["import", bundle, file]) do
    with {:ok, %{size: size, type: :regular}} when size <= 134_217_728 <- File.stat(file),
         {:ok, bytes} <- File.read(file) do
      Files.import_quiesced(bundle, bytes)
    else
      {:ok, _} -> {:error, :limit_exceeded}
      {:error, _} = error -> error
    end
  end

  def run(_), do: {:error, :invalid_command}

  defp namespace(id, action) do
    case Enum.find(Bundle.configured(), &(&1.id == id)) do
      %{bucket: bucket} -> action.(bucket)
      nil -> {:error, :forbidden}
    end
  end
end
