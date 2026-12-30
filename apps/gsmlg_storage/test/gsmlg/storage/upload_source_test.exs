defmodule GSMLG.Storage.UploadSourceTest do
  use ExUnit.Case, async: false

  alias GSMLG.Storage
  alias GSMLG.Storage.{UploadSlots, UploadSource}

  @chunk 65_536
  @part 5 * 1024 * 1024
  @moduletag :tmp_dir

  test "file sizes at part boundaries produce bounded reads and exact digests", %{tmp_dir: dir} do
    path = Path.join(dir, "sample.dat")

    for size <- [0, @chunk - 1, @chunk, @chunk + 1, @part, @part + 1] do
      sparse(path, size)

      assert :ok =
               UploadSource.with_file(path, "sample.dat", @part + 1, fn source ->
                 assert source.size == size
                 assert length(source.parts) == if(size > @part, do: 2, else: 1)

                 {n, hash} =
                   source.parts
                   |> Stream.flat_map(&UploadSource.stream(source, &1))
                   |> Enum.reduce({0, :crypto.hash_init(:sha256)}, fn chunk, {n, hash} ->
                     assert byte_size(chunk) <= @chunk
                     {n + byte_size(chunk), :crypto.hash_update(hash, chunk)}
                   end)

                 assert n == size
                 assert Base.encode16(:crypto.hash_final(hash), case: :lower) == source.checksum
                 :ok
               end)
    end
  end

  test "part planning respects both S3 and embedded ESS transaction limits through 5 GiB" do
    assert UploadSource.part_size(40 * @part) == @part
    assert UploadSource.part_size(40 * @part + 1) == @part + @chunk
    assert UploadSource.part_size(5 * 1024 * 1024 * 1024) == 128 * 1024 * 1024

    for size <- @part..(5 * 1024 * 1024 * 1024)//@chunk, delta <- [-1, 0, 1] do
      bytes = size + delta
      part = UploadSource.part_size(bytes)
      assert part >= @part and rem(part, @chunk) == 0
      assert div(bytes + part - 1, part) <= 40
    end
  end

  if System.get_env("STORAGE_UPLOAD_SCALE") == "1" do
    @tag timeout: 600_000
    test "the full 5 GiB source is hashed and replayed in bounded chunks", %{tmp_dir: dir} do
      size = 5 * 1024 * 1024 * 1024
      path = Path.join(dir, "large.bin")
      part_size = UploadSource.part_size(size)
      sparse(path, size)

      File.open!(path, [:read, :write, :binary], fn io ->
        for n <- 0..39, do: :ok = :file.pwrite(io, n * part_size, <<n>>)
      end)

      assert :ok =
               UploadSource.with_file(path, "large.bin", size, fn source ->
                 assert length(source.parts) == 40

                 {count, hash} =
                   Enum.reduce(Enum.with_index(source.parts), {0, :crypto.hash_init(:sha256)}, fn
                     {part, n}, {offset, hash} ->
                       assert part.offset == offset
                       assert part.size == part_size
                       check_part(source, part, n, hash)
                   end)

                 assert count == size
                 assert Base.encode16(:crypto.hash_final(hash), case: :lower) == source.checksum
                 :ok
               end)
    end

    defp check_part(source, part, n, hash) do
      chunks = UploadSource.stream(source, part)

      Enum.reduce(chunks, {part.offset, hash}, fn bytes, {pos, state} ->
        assert byte_size(bytes) == @chunk
        if pos == part.offset, do: assert(:binary.first(bytes) == n)
        {pos + byte_size(bytes), :crypto.hash_update(state, bytes)}
      end)
    end
  end

  test "a one-shot stream is bounded before enumeration, per chunk and at EOF" do
    forbidden = fn _ -> flunk("invalid stream reached the storage backend") end
    never = Stream.map([:first], fn _ -> flunk("oversized stream consumed") end)

    assert {:error, {:file_too_large, 11, 10}} =
             UploadSource.with_stream(never, "f", 11, 10, forbidden)

    assert {:error, :upload_integrity_failed} =
             UploadSource.with_stream(["ab"], "f", 3, 3, forbidden)

    assert {:error, :invalid_upload_chunk} =
             UploadSource.with_stream(["abcd"], "f", 3, 3, forbidden)

    oversize = Stream.concat([:binary.copy("z", @chunk + 1)], never)

    assert {:error, :invalid_upload_chunk} =
             UploadSource.with_stream(oversize, "f", @part, @part, forbidden)
  end

  test "a sparse file above the limit fails before any manifest, body scan or upload", %{
    tmp_dir: dir
  } do
    limit = Storage.max_file_size()
    size = limit + 1
    path = Path.join(dir, "oversize")
    sparse(path, size)

    for input <- [path, %Plug.Upload{path: path, filename: "plain.txt"}] do
      assert {:error, {:file_too_large, ^size, ^limit}} =
               Storage.upload(input, "tenant", "attachment")
    end
  end

  test "a path replacement cannot change the pinned file and an in-place change fails", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "file.txt")
    original = String.duplicate("x", @chunk + 1)
    File.write!(path, original)

    UploadSource.with_file(path, "file.txt", @part, fn source ->
      File.rename!(path, path <> ".original")
      File.write!(path, "replacement")
      [part] = source.parts
      assert Enum.join(UploadSource.stream(source, part)) == original
      File.write!(path <> ".original", String.duplicate("y", byte_size(original)))
      assert_raise UploadSource.ReadError, fn -> Stream.run(UploadSource.stream(source, part)) end
      File.write!(path <> ".original", original <> "extra")
      assert_raise UploadSource.ReadError, fn -> Stream.run(UploadSource.stream(source, part)) end
      File.write!(path <> ".original", "short")
      assert_raise UploadSource.ReadError, fn -> Stream.run(UploadSource.stream(source, part)) end
    end)
  end

  test "the text probe carries split UTF-8 and validates the final chunk", %{tmp_dir: dir} do
    path = Path.join(dir, "log")
    text = String.duplicate("a", @chunk - 1) <> "读"

    for {data, mime} <- [{text, "text/markdown"}, {text <> <<0>>, "application/octet-stream"}] do
      File.write!(path, data)
      assert ^mime = UploadSource.with_file(path, "log.md", @part, & &1.content_type)
    end
  end

  test "no queue when transfer slots are occupied, release on exceptions" do
    old = Application.fetch_env(:gsmlg_storage, :upload_slots)

    on_exit(fn ->
      case old do
        :error -> Application.delete_env(:gsmlg_storage, :upload_slots)
        {:ok, value} -> Application.put_env(:gsmlg_storage, :upload_slots, value)
      end
    end)

    Application.put_env(:gsmlg_storage, :upload_slots, %{transfer: 1})

    assert_raise RuntimeError, fn ->
      UploadSlots.run(:transfer, fn ->
        assert {:error, :upload_busy} =
                 Storage.upload({"file.txt", "body"}, "tenant", "attachment")

        raise "interrupted"
      end)
    end

    assert :ok = UploadSlots.run(:transfer, fn -> :ok end)
  end

  defp sparse(path, 0), do: File.write!(path, "")

  defp sparse(path, size) do
    File.open!(path, [:write, :binary], fn io ->
      :ok = :file.pwrite(io, size - 1, <<0>>)
    end)
  end
end
