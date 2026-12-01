defmodule GSMLG.GaoKnowledge.Operator do
  @moduledoc "Release-callable migration, verification, archive and rebuild commands."

  alias ExStorageService.Metadata.FilesystemNamespace
  alias GSMLG.GaoKnowledge.{Bundle, Files, Migration, Reconciler}

  def run(["status"]), do: {:ok, Migration.status()}
  def run(["status", bundle]), do: {:ok, Reconciler.status(bundle)}
  def run(["scan", bundle]), do: Reconciler.step(bundle, force: true)
  def run(["rebuild", bundle]), do: Reconciler.rebuild(bundle)
  def run(["plan", bundle]), do: Migration.plan(bundle)
  def run(["abort-before-copy", bundle]), do: Migration.abort_before_copy(bundle)

  def run(["namespace-status", bundle]),
    do: namespace(bundle, &FilesystemNamespace.status/1)

  def run(["namespace-validate", bundle]),
    do: namespace(bundle, &FilesystemNamespace.validate/1)

  def run(["namespace-enable", bundle]),
    do: namespace(bundle, &FilesystemNamespace.enable/1)

  def run(["plan", bundle, "--paths", file]) do
    with {:ok, paths} <- read_paths(file), do: Migration.plan(bundle, paths: paths)
  end

  def run(["freeze", bundle, "--protected-storage"]),
    do: Migration.freeze(bundle, protected_storage: true)

  def run(["freeze", bundle, "--protected-storage", "--paths", file]) do
    with {:ok, paths} <- read_paths(file),
         do: Migration.freeze(bundle, protected_storage: true, paths: paths)
  end

  def run(["copy", run_id, "--protected-storage"]),
    do: Migration.copy(run_id, protected_storage: true)

  def run(["verify", run_id, "--protected-storage"]),
    do: Migration.verify(run_id, protected_storage: true)

  def run(["cutover", run_id, "--protected-storage"]),
    do: Migration.cutover(run_id, protected_storage: true)

  def run(["replan", run_id, bundle, "--protected-storage"]),
    do: Migration.replan(run_id, bundle, protected_storage: true)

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

  defp read_paths(file) do
    with {:ok, bytes} <- File.read(file),
         {:ok, paths} when is_map(paths) <- Jason.decode(bytes) do
      {:ok, paths}
    else
      _ -> {:error, :invalid_path_map}
    end
  end
end
