defmodule GSMLG.Storage.UploadSource do
  @moduledoc """
  Checks one open file before publishing its manifest. A scan retains only
  the MIME probe, the object SHA-256 and small signing records per S3 part.
  The HTTP producer reads the same descriptor on demand, never a reopened path.
  """

  alias GSMLG.Storage.{ContentType, UploadDisk}

  defmodule ReadError do
    defexception message: "upload source changed during transfer"
  end

  @chunk 65_536
  @min_part 5 * 1024 * 1024

  # The embedded ESS removes two metadata keys per part and updates its
  # listing index in a single Concord transaction (128 operations). Leave
  # room for the index entries. Only the signing range grows, never a read.
  @max_parts 40

  @doc "Choose a 64 KiB aligned S3 part size for the supported upload range."
  def part_size(size) when is_integer(size) and size >= 0 do
    span = @max_parts * @chunk
    max(@min_part, div(size + span - 1, span) * @chunk)
  end

  def with_file(path, name, limit, fun) do
    with {:ok, %{type: :regular, size: size}} <- File.stat(path),
         :ok <- check_size(size, limit),
         {:ok, io} <- File.open(path, [:read, :binary]) do
      try do
        with {:ok, source} <- scan(io, name, size), do: fun.(source)
      after
        File.close(io)
      end
    else
      {:ok, _} -> {:error, :invalid_input}
      {:error, {:file_too_large, _, _}} = error -> error
      {:error, reason} -> {:error, {:file_read_error, reason}}
    end
  end

  def with_stream(chunks, name, size, limit, fun) do
    with :ok <- check_size(size, limit),
         true <- not is_nil(Enumerable.impl_for(chunks)) do
      UploadDisk.temporary(size, fn path ->
        with {:ok, result} <-
               File.open(path, [:raw, :write, :binary], &stage(path, &1, chunks, size)),
             :ok <- result do
          with_file(path, name, size, fun)
        end
      end)
    else
      false -> {:error, :invalid_input}
      {:error, _} = error -> error
    end
  end

  defp stage(path, io, chunks, size) do
    chunks
    |> Enum.reduce_while(size, fn
      chunk, left
      when is_binary(chunk) and byte_size(chunk) in 1..@chunk and byte_size(chunk) <= left ->
        case UploadDisk.write(path, io, chunk) do
          :ok -> {:cont, left - byte_size(chunk)}
          {:error, :upload_capacity} = error -> {:halt, error}
          {:error, _} -> {:halt, {:error, :upload_write_failed}}
        end

      _, _ ->
        {:halt, {:error, :invalid_upload_chunk}}
    end)
    |> case do
      0 -> :ok
      {:error, _} = error -> error
      _ -> {:error, :upload_integrity_failed}
    end
  end

  def with_bytes(bytes, name, limit, fun) do
    with :ok <- check_size(byte_size(bytes), limit),
         {:ok, source} <- scan(bytes, name, byte_size(bytes)),
         do: fun.(source)
  end

  defp check_size(size, limit) when size > limit, do: {:error, {:file_too_large, size, limit}}
  defp check_size(_, _), do: :ok

  defp scan(input, name, size) do
    state = %{
      hash: :crypto.hash_init(:sha256),
      mime: ContentType.start_detection(),
      parts: [],
      part_size: part_size(size)
    }

    with {:ok, state} <- scan_parts(input, 0, size, state),
         :ok <- check_end(input, size) do
      {:ok,
       %{
         input: input,
         size: size,
         checksum: hex(state.hash),
         content_type: ContentType.finish(state.mime, name),
         parts: Enum.reverse(state.parts)
       }}
    end
  end

  defp scan_parts(input, offset, left, state) do
    count = min(left, state.part_size)
    # Content-MD5 is the S3 transport header. SHA-256 binds both the
    # signed request and the actual bytes independently of that header.
    hashes = {:crypto.hash_init(:sha256), :crypto.hash_init(:md5)}

    with {:ok, state, {sha, md5}} <- scan_part(input, offset, count, state, hashes) do
      part = %{
        offset: offset,
        size: count,
        sha: hex(sha),
        md5: Base.encode64(:crypto.hash_final(md5))
      }

      state = %{state | parts: [part | state.parts]}

      if left == count,
        do: {:ok, state},
        else: scan_parts(input, offset + count, left - count, state)
    end
  end

  defp scan_part(_, _, 0, state, hashes), do: {:ok, state, hashes}

  defp scan_part(input, offset, left, state, {sha, md5}) do
    n = min(@chunk, left)

    with {:ok, bytes} <- read(input, offset, n) do
      state = %{
        state
        | hash: :crypto.hash_update(state.hash, bytes),
          mime: ContentType.feed(state.mime, bytes)
      }

      hashes = {:crypto.hash_update(sha, bytes), :crypto.hash_update(md5, bytes)}
      scan_part(input, offset + n, left - n, state, hashes)
    end
  end

  defp read(input, offset, n) when is_binary(input), do: {:ok, binary_part(input, offset, n)}

  defp read(io, offset, n) do
    case :file.pread(io, offset, n) do
      {:ok, bytes} when byte_size(bytes) == n -> {:ok, bytes}
      _ -> {:error, :upload_integrity_failed}
    end
  end

  defp check_end(input, _) when is_binary(input), do: :ok

  defp check_end(io, size) do
    if :file.pread(io, size, 1) == :eof, do: :ok, else: {:error, :upload_integrity_failed}
  end

  defp hex(hash), do: hash |> :crypto.hash_final() |> Base.encode16(case: :lower)

  @doc "Verify bytes again before sending the last chunk, even for an unsigned test backend."
  def stream(%{input: input, size: size}, part) do
    Stream.unfold({part.offset, part.size, :crypto.hash_init(:sha256)}, fn
      :done ->
        nil

      {offset, left, hash} ->
        n = min(@chunk, left)

        with {:ok, bytes} <- read_chunk(input, offset, n) do
          hash = :crypto.hash_update(hash, bytes)

          cond do
            left > n -> {bytes, {offset + n, left - n, hash}}
            hex(hash) != part.sha -> raise ReadError
            offset + n == size and check_end(input, size) != :ok -> raise ReadError
            true -> {bytes, :done}
          end
        else
          _ -> raise ReadError
        end
    end)
  end

  defp read_chunk(_, _, 0), do: {:ok, ""}
  defp read_chunk(input, offset, n), do: read(input, offset, n)
end
