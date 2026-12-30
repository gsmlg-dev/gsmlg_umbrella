defmodule GSMLG.Browser.ArtifactContent do
  @moduledoc false

  alias GSMLG.Storage.{ByteRange, Catalog, S3Client}

  @inline_chunk_size 65_536

  # The caller has already selected a verified artifact belonging to the actor.
  # Keep the manifest and GET on one backend even if configuration changes.
  def stream(artifact, range, start, write, opts \\ [])

  def stream(%{source: {:storage, id}, size: size, sha256: digest}, range, start, write, opts) do
    with {:ok, backend} <- S3Client.capture_backend(),
         {:ok, %{status: "active", size: ^size, checksum: ^digest} = file} <-
           Catalog.fetch(id, backend: backend) do
      S3Client.stream_object(backend, file.s3_key, size, range, start, write, opts)
    else
      _ -> {:error, :storage_failed}
    end
  end

  def stream(%{source: {:inline, bytes}, size: size}, range, start, write, _opts)
      when byte_size(bytes) == size do
    {first, last, sink} =
      case range do
        :full ->
          {0, size - 1, start.(200, size, nil)}

        {first, last} ->
          content_range = "bytes #{first}-#{last}/#{size}"
          {first, last, start.(206, last - first + 1, content_range)}
      end

    first
    |> ByteRange.chunks(last, @inline_chunk_size)
    |> Enum.reduce_while({:ok, sink}, fn {from, to}, {:ok, acc} ->
      case write.(acc, binary_part(bytes, from, to - from + 1)) do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, _} -> {:halt, {:interrupted, :closed, acc}}
      end
    end)
  end

  def stream(_invalid, _range, _start, _write, _opts), do: {:error, :storage_failed}
end
