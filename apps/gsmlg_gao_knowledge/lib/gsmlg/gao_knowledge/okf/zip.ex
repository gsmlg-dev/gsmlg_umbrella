defmodule GSMLG.GaoKnowledge.Okf.Zip do
  @moduledoc false

  import Bitwise

  @central 0x02014B50
  @local 0x04034B50
  @end_signature <<0x06054B50::little-32>>
  @permitted_flags 0x080E
  @max_archive_bytes 128 * 1024 * 1024
  @max_entries 20_000

  def encode(entries) do
    with :ok <-
           check_limits(
             length(entries),
             Enum.sum_by(entries, fn {_, bytes} -> byte_size(bytes) end)
           ) do
      files = Enum.map(entries, fn {path, bytes} -> {String.to_charlist(path), bytes} end)

      case :zip.create(~c"bundle.zip", files, [:memory]) do
        {:ok, {_, archive}} when byte_size(archive) <= @max_archive_bytes -> {:ok, archive}
        {:ok, _} -> error(:archive_limit)
        {:error, reason} -> error(:invalid_archive, nil, reason)
      end
    end
  end

  # OTP's extract API can normalize absolute paths before reporting names, and
  # its table omits Unix file types. Check the original central and local ZIP
  # headers before returning any content, without extracting onto the host.
  def list(archive) when is_binary(archive) and byte_size(archive) <= @max_archive_bytes do
    with {:ok, size, offset, count} <- directory(archive),
         :ok <- check_limits(count, 0),
         {:ok, entries} <- central_entries(binary_part(archive, offset, size), count, [], 0) do
      {:ok, entries, offset}
    end
  end

  def list(_), do: error(:archive_limit)

  defp directory(archive) do
    tail_size = min(byte_size(archive), 65_557)
    start = byte_size(archive) - tail_size
    tail = binary_part(archive, start, tail_size)

    tail
    |> :binary.matches(@end_signature)
    |> Enum.reverse()
    |> Enum.find_value(error(:invalid_archive), fn {pos, 4} ->
      case binary_part(tail, pos + 4, tail_size - pos - 4) do
        <<0::32, count::little-16, count::little-16, size::little-32, offset::little-32,
          comment_size::little-16, _comment::binary-size(comment_size)>>
        when offset + size == pos + start ->
          {:ok, size, offset, count}

        _ ->
          nil
      end
    end)
  end

  defp central_entries(<<>>, 0, entries, _total), do: {:ok, Enum.reverse(entries)}

  defp central_entries(
         <<@central::little-32, made_by::little-16, _version::16, flags::little-16,
           method::little-16, _dates::32, crc::little-32, compressed::little-32, size::little-32,
           name_size::little-16, extra_size::little-16, comment_size::little-16, 0::16,
           _internal_attrs::16, attrs::little-32, offset::little-32, name::binary-size(name_size),
           _extra::binary-size(extra_size), _comment::binary-size(comment_size), rest::binary>>,
         count,
         entries,
         total
       )
       when count > 0 do
    with :ok <- check_limits(count, total + size),
         :ok <- allowed_encoding(name, flags, method, compressed),
         {:ok, type} <- file_type(name, made_by, attrs) do
      entry = %{
        name: name,
        type: type,
        flags: flags,
        method: method,
        crc: crc,
        compressed: compressed,
        size: size,
        offset: offset
      }

      central_entries(rest, count - 1, [entry | entries], total + size)
    end
  end

  defp central_entries(_, _, _, _), do: error(:invalid_archive)

  defp allowed_encoding(name, flags, method, compressed) do
    if (flags &&& bnot(@permitted_flags)) == 0 and method in [0, 8] and
         compressed <= @max_archive_bytes do
      :ok
    else
      error(:unsupported_zip_entry, name)
    end
  end

  defp file_type(name, made_by, attrs) do
    directory? = String.ends_with?(name, "/")
    unix_mode = if (made_by >>> 8) in [3, 19], do: attrs >>> 16 &&& 0xF000, else: 0

    case {unix_mode, directory?} do
      {mode, false} when mode in [0, 0x8000] -> {:ok, :regular}
      {mode, true} when mode in [0, 0x4000] -> {:ok, :directory}
      _ -> error(:unsupported_file_type, name)
    end
  end

  def read_member(archive, %{name: name, offset: offset} = entry, central_offset) do
    with true <- offset < central_offset,
         {:ok, compressed} <-
           local_data(binary_part(archive, offset, central_offset - offset), entry),
         {:ok, bytes} <- decompress(entry.method, compressed, entry.size),
         true <- byte_size(bytes) == entry.size and :erlang.crc32(bytes) == entry.crc do
      {:ok, bytes}
    else
      _ -> error(:invalid_archive_entry, name)
    end
  end

  defp local_data(
         <<@local::little-32, _version::16, flags::little-16, method::little-16, _dates::32,
           crc::little-32, length::little-32, size::little-32, name_size::little-16,
           extra_size::little-16, name::binary-size(name_size), _extra::binary-size(extra_size),
           rest::binary>>,
         %{
           flags: flags,
           method: method,
           name: name,
           compressed: compressed,
           crc: expected_crc,
           size: expected_size
         }
       )
       when byte_size(rest) >= compressed do
    if (flags &&& 8) == 8 or {crc, length, size} == {expected_crc, compressed, expected_size} do
      {:ok, binary_part(rest, 0, compressed)}
    end
  end

  defp local_data(_, _), do: :error

  defp decompress(0, bytes, _), do: {:ok, bytes}

  defp decompress(8, bytes, size) do
    stream = :zlib.open()

    try do
      :ok = :zlib.inflateInit(stream, -15, :error)
      result = inflate(stream, bytes, size, [])
      :ok = :zlib.inflateEnd(stream)
      result
    catch
      :error, _ -> :error
    after
      :zlib.close(stream)
    end
  end

  defp inflate(stream, input, remaining, acc) do
    {progress, chunks} = :zlib.safeInflate(stream, input)
    remaining = remaining - :erlang.iolist_size(chunks)

    cond do
      remaining < 0 -> :error
      progress == :finished -> {:ok, [chunks | acc] |> Enum.reverse() |> IO.iodata_to_binary()}
      true -> inflate(stream, <<>>, remaining, [chunks | acc])
    end
  end

  defp check_limits(count, size) when count <= @max_entries and size <= @max_archive_bytes,
    do: :ok

  defp check_limits(_, _), do: error(:archive_limit)

  defp error(code, path \\ nil, reason \\ nil),
    do: {:error, [%{code: code, path: path, reason: reason}]}
end
