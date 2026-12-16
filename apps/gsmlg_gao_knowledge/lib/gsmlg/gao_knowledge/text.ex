defmodule GSMLG.GaoKnowledge.Text do
  @moduledoc "Byte-preserving range reads and exact replacements for existing text files."

  @max_edits 100
  @max_input 262_144
  @max_source 4_194_304
  @max_read 262_144

  def edit(source, edits)
      when is_binary(source) and is_list(edits) and edits != [] do
    with :ok <- validate_text(source),
         true <- byte_size(source) <= @max_source and length(edits) <= @max_edits,
         {:ok, edits} <- validate_edits(edits, @max_input, []),
         {:ok, ranges} <- locate(source, edits),
         {:ok, result} <- replace(source, Enum.sort(ranges)) do
      if byte_size(result) <= @max_source, do: {:ok, result}, else: {:error, :limit_exceeded}
    else
      false -> {:error, :limit_exceeded}
      {:error, _} = error -> error
    end
  end

  def edit(_source, _edits), do: {:error, :invalid_edit}

  @doc "A complete admin document within the editing limit, or a bounded preview."
  def document(source) when is_binary(source) and byte_size(source) <= @max_source do
    with :ok <- validate_text(source), do: {:ok, page(source, 0, 1, byte_size(source))}
  end

  def document(source), do: read(source, {:line, 1}, 10_000, @max_read)

  def replace_document(source, text)
      when is_binary(source) and byte_size(source) <= @max_source and
             is_binary(text) and byte_size(text) <= @max_source do
    with :ok <- validate_text(source), :ok <- validate_text(text), do: {:ok, text}
  end

  def replace_document(_source, _text), do: {:error, :limit_exceeded}

  def read(source, selection, line_count, max_bytes)
      when is_binary(source) and is_integer(line_count) and line_count in 1..10_000 and
             is_integer(max_bytes) and max_bytes in 1..@max_read do
    with :ok <- validate_text(source),
         {:ok, offset, line} <- position(source, selection) do
      length = line_span(source, offset, line_count, max_bytes)
      length = utf8_length(source, offset, length)

      if length == 0 and offset < byte_size(source) do
        {:error, :limit_exceeded}
      else
        {:ok, page(source, offset, line, length)}
      end
    end
  end

  def read(_source, _selection, _line_count, _max_bytes), do: {:error, :invalid_range}

  defp validate_text(source) do
    if String.valid?(source) and :binary.match(source, <<0>>) == :nomatch,
      do: :ok,
      else: {:error, :unsupported_media}
  end

  defp validate_edits([], _remaining, acc), do: {:ok, Enum.reverse(acc)}

  defp validate_edits([%{"old_text" => old, "new_text" => new} | rest], remaining, acc)
       when is_binary(old) and is_binary(new) do
    remaining = remaining - byte_size(old) - byte_size(new)

    with true <- remaining >= 0,
         :ok <- validate_text(old),
         :ok <- validate_text(new) do
      validate_edits(rest, remaining, [{old, new} | acc])
    else
      false -> {:error, :limit_exceeded}
      {:error, _} -> {:error, :invalid_utf8}
    end
  end

  defp validate_edits(_edits, _remaining, _acc), do: {:error, :invalid_edit}

  defp locate("", [{"", new}]), do: {:ok, [{0, 0, new}]}

  defp locate(source, edits) do
    Enum.reduce_while(edits, {:ok, []}, fn {old, new}, {:ok, acc} ->
      case unique_match(source, old) do
        {:ok, offset, length} -> {:cont, {:ok, [{offset, length, new} | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp unique_match(_source, ""), do: {:error, :invalid_edit}

  defp unique_match(source, old) do
    case :binary.match(source, old) do
      :nomatch ->
        {:error, :missing_match}

      {offset, length} ->
        start = offset + 1

        case :binary.match(source, old, scope: {start, byte_size(source) - start}) do
          :nomatch -> {:ok, offset, length}
          _ -> {:error, :ambiguous_match}
        end
    end
  end

  defp replace(source, ranges) do
    ranges
    |> Enum.reduce_while({:ok, 0, []}, fn
      {offset, length, new}, {:ok, previous, acc} when offset >= previous ->
        untouched = binary_part(source, previous, offset - previous)
        {:cont, {:ok, offset + length, [acc, untouched, new]}}

      _, _ ->
        {:halt, {:error, :overlapping_edits}}
    end)
    |> case do
      {:ok, offset, parts} ->
        tail = binary_part(source, offset, byte_size(source) - offset)
        {:ok, IO.iodata_to_binary([parts, tail])}

      {:error, _} = error ->
        error
    end
  end

  defp position(source, {:line, line}) when is_integer(line) and line > 0 do
    seek_line(source, 0, 1, line)
  end

  defp position(source, {:offset, offset, line})
       when is_integer(offset) and offset >= 0 and offset < byte_size(source) and
              is_integer(line) and line > 0 do
    if utf8_boundary?(source, offset), do: {:ok, offset, line}, else: {:error, :invalid_range}
  end

  defp position(_source, _selection), do: {:error, :invalid_range}

  defp seek_line(_source, offset, line, line), do: {:ok, offset, line}

  defp seek_line(source, offset, current, line) do
    case :binary.match(source, "\n", scope: {offset, byte_size(source) - offset}) do
      {newline, 1} when newline + 1 < byte_size(source) ->
        seek_line(source, newline + 1, current + 1, line)

      _ ->
        {:error, :range_unavailable}
    end
  end

  defp line_span(source, start, count, max_bytes) do
    stop = min(start + max_bytes, byte_size(source))
    line_end(source, start, stop, count) - start
  end

  defp line_end(_source, cursor, _stop, 0), do: cursor

  defp line_end(source, cursor, stop, remaining) do
    case :binary.match(source, "\n", scope: {cursor, stop - cursor}) do
      {newline, 1} -> line_end(source, newline + 1, stop, remaining - 1)
      :nomatch -> stop
    end
  end

  defp utf8_length(_source, _offset, 0), do: 0

  defp utf8_length(source, offset, length) do
    if utf8_boundary?(source, offset + length),
      do: length,
      else: utf8_length(source, offset, length - 1)
  end

  defp utf8_boundary?(source, offset) when offset == byte_size(source), do: true
  defp utf8_boundary?(source, offset), do: :binary.at(source, offset) not in 128..191

  defp page(source, offset, line, length) do
    text = binary_part(source, offset, length)
    end_offset = offset + length
    next_line = line + length(:binary.matches(text, "\n"))

    %{
      text: text,
      byte_count: length,
      start_byte: offset,
      end_byte: end_offset,
      start_line: line,
      end_line: if(length > 0 and :binary.last(text) == ?\n, do: next_line - 1, else: next_line),
      truncated: end_offset < byte_size(source),
      next: if(end_offset < byte_size(source), do: {end_offset, next_line})
    }
  end
end
