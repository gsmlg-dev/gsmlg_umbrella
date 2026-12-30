defmodule GSMLG.Storage.ImageProcessor do
  @moduledoc """
  Image processing using Vix/libvips for memory-efficient variant generation.

  Falls back gracefully if Vix is not available — variants simply won't be generated.
  """

  @compile {:no_warn_undefined, [Vix.Vips.Image, Vix.Vips.Operation]}

  require Logger

  alias GSMLG.Storage.{ContentType, S3Client, UploadDisk, UploadSource}
  alias Vix.Vips.{Image, Operation}

  @max_source_bytes 64 * 1024 * 1024
  @max_pixels 24_000_000
  @max_dimension 16_384
  @max_thumbnail 4096

  @doc false
  def eligible(file) do
    cond do
      not ContentType.image?(file.content_type) -> {:error, :not_an_image}
      file.size > @max_source_bytes -> {:error, :image_too_large}
      file.content_type == "image/svg+xml" -> {:error, :unsupported_image}
      true -> :ok
    end
  end

  @doc "Spool a size-checked source to a private file and probe its header before decoding."
  def with_original(file, backend, fun) do
    with :ok <- eligible(file),
         true <- vix_available?() do
      UploadDisk.temporary(file.size, fn path ->
        with :ok <- download(file, backend, path),
             {:ok, image} <- Image.new_from_file(path, access: :VIPS_ACCESS_SEQUENTIAL),
             :ok <- check_header(Image.headers(image)) do
          fun.(path)
        end
      end)
    else
      false -> {:error, :vix_not_available}
      error -> error
    end
  end

  defp download(file, backend, path) do
    with {:ok, io} <- File.open(path, [:binary, :write]) do
      try do
        start = fn _, _, _ -> :crypto.hash_init(:sha256) end

        write = fn hash, bytes ->
          with :ok <- UploadDisk.write(path, io, bytes),
               do: {:ok, :crypto.hash_update(hash, bytes)}
        end

        case S3Client.stream_object(backend, file.s3_key, file.size, :full, start, write,
               resume: true
             ) do
          {:ok, hash} ->
            digest = Base.encode16(:crypto.hash_final(hash), case: :lower)
            if file.checksum in [nil, digest], do: :ok, else: {:error, :image_integrity_failed}

          _ ->
            {:error, :image_read_failed}
        end
      after
        File.close(io)
      end
    end
  end

  defp check_header(%{width: w, height: h, bands: bands, format: format} = header) do
    if w in 1..@max_dimension and h in 1..@max_dimension and w * h <= @max_pixels and
         bands in 1..4 and header[:"n-pages"] in [nil, 1] and
         format in [:VIPS_FORMAT_UCHAR, :VIPS_FORMAT_USHORT] do
      :ok
    else
      {:error, :image_decode_limit}
    end
  end

  @doc "Render a bounded thumbnail directly to disk, then reopen it as a checked upload source."
  def with_thumbnail(path, opts, fun) do
    width = opts[:width]
    height = opts[:height] || width

    if width in 1..@max_thumbnail and height in 1..@max_thumbnail do
      UploadDisk.temporary(@max_source_bytes, fn dst ->
        with :ok <- render(path, dst, width, height, opts) do
          UploadSource.with_file(dst, "thumbnail", @max_source_bytes, fun)
        end
      end)
    else
      {:error, :invalid_dimensions}
    end
  end

  defp render(path, dst, width, height, opts) do
    crop = if opts[:crop] == :center, do: :VIPS_INTERESTING_CENTRE, else: :VIPS_INTERESTING_NONE
    quality = opts[:quality] || 80

    {suffix, save_opts} =
      case opts[:format] do
        "webp" -> {".webp", [strip: true, Q: quality]}
        "png" -> {".png", [strip: true]}
        _ -> {".jpg", [strip: true, Q: quality]}
      end

    with {:ok, image} <- Operation.thumbnail(path, width, height: height, crop: crop) do
      stream = Image.write_to_stream(image, suffix, save_opts)

      with {:ok, result} <-
             File.open(dst, [:write, :raw, :binary], &write_image(dst, &1, stream)),
           do: result
    end
  rescue
    _ -> {:error, :image_processing_failed}
  end

  defp write_image(path, io, stream) do
    Enum.reduce_while(stream, @max_source_bytes, fn chunk, left ->
      size = IO.iodata_length(chunk)

      with true <- size <= left, :ok <- UploadDisk.write(path, io, chunk) do
        {:cont, left - size}
      else
        false -> {:halt, {:error, :image_too_large}}
        error -> {:halt, error}
      end
    end)
    |> case do
      left when is_integer(left) -> :ok
      error -> error
    end
  end

  @doc """
  Processes image data according to the given options.

  ## Options
  - `:width` - target width
  - `:height` - target height
  - `:crop` - crop mode (`:center`)
  - `:format` - output format ("webp", "jpeg", "png")
  - `:quality` - output quality (1-100, default 80)

  Returns `{:ok, processed_binary}` or `{:error, reason}`.
  """
  def process(data, opts) when is_binary(data) do
    if vix_available?() do
      do_process(data, opts)
    else
      {:error, :vix_not_available}
    end
  end

  defp do_process(data, opts) do
    width = opts[:width]
    height = opts[:height]
    crop = opts[:crop]
    format = opts[:format] || "jpeg"
    quality = opts[:quality] || 80

    try do
      image =
        cond do
          width && height && crop == :center ->
            Vix.Vips.Operation.thumbnail_buffer!(data, width,
              height: height,
              crop: :VIPS_INTERESTING_CENTRE
            )

          width && height ->
            Vix.Vips.Operation.thumbnail_buffer!(data, width, height: height)

          width ->
            Vix.Vips.Operation.thumbnail_buffer!(data, width)

          true ->
            {:ok, img} = Vix.Vips.Image.new_from_buffer(data)
            img
        end

      case format do
        "webp" ->
          {:ok, binary} = Vix.Vips.Image.write_to_buffer(image, ".webp[Q=#{quality}]")
          {:ok, binary}

        "png" ->
          {:ok, binary} = Vix.Vips.Image.write_to_buffer(image, ".png")
          {:ok, binary}

        _ ->
          {:ok, binary} = Vix.Vips.Image.write_to_buffer(image, ".jpg[Q=#{quality}]")
          {:ok, binary}
      end
    rescue
      e ->
        Logger.error("Image processing failed: #{inspect(e)}")
        {:error, {:processing_failed, e}}
    end
  end

  defp vix_available? do
    Code.ensure_loaded?(Vix.Vips.Image)
  end
end
