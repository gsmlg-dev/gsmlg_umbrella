defmodule GSMLG.GaoKnowledge.Backup.Manifest do
  @moduledoc false

  alias ExStorageService.Storage.Tags
  alias GSMLG.GaoKnowledge.{Archive, Bundle}
  alias GSMLG.Storage.BackupStore

  @format "gao-knowledge-s3-v1"
  @attributes ~w(cache_control content_disposition content_encoding content_language expires storage_class system_headers tags)a

  def encode(bundle, files, created_at \\ DateTime.to_iso8601(DateTime.utc_now())) do
    data = %{
      "format" => @format,
      "bundle" => bundle,
      "created_at" => created_at,
      "files" => files
    }

    with {:ok, bytes} <- Jason.encode(data),
         {:ok, _} <- decode(bytes) do
      {:ok, bytes}
    else
      _ -> {:error, :invalid_backup_manifest}
    end
  end

  def decode(bytes) do
    with {:ok,
          %{"format" => @format, "bundle" => id, "created_at" => time, "files" => files} =
            manifest} <-
           Jason.decode(bytes),
         true <- map_size(manifest) == 4 and is_binary(time) and is_list(files),
         true <- is_binary(id) and Regex.match?(~r/\A[a-zA-Z0-9_-]{1,64}\z/, id),
         {:ok, _, _} <- DateTime.from_iso8601(time),
         true <- Enum.all?(files, &valid_file?/1),
         :ok <- Archive.validate_paths(Enum.map(files, & &1["path"])) do
      {:ok, manifest}
    else
      _ -> {:error, :invalid_backup_manifest}
    end
  end

  def entry(head, path) do
    %{
      "path" => path,
      "size" => head.size,
      "sha256" => head.digest,
      "content_type" => head.content_type,
      "metadata" => head.metadata,
      "attributes" =>
        Map.new(Map.take(head.attributes, @attributes), fn {key, value} ->
          {Atom.to_string(key), encode_attribute(key, value)}
        end)
    }
  end

  def properties(file) do
    attrs =
      for key <- @attributes,
          name = Atom.to_string(key),
          Map.has_key?(file["attributes"], name),
          into: %{},
          do: {key, decode_attribute(key, file["attributes"][name])}

    %{content_type: file["content_type"], metadata: file["metadata"], attributes: attrs}
  end

  defp valid_file?(
         %{
           "path" => path,
           "size" => size,
           "sha256" => sha,
           "blocks" => blocks,
           "content_type" => type,
           "metadata" => metadata,
           "attributes" => attrs
         } = file
       )
       when map_size(file) == 7 and is_integer(size) and size >= 0 and is_list(blocks) and
              is_binary(type) and is_map(attrs) do
    match?({:ok, ^path}, Bundle.key(%{prefix: ""}, path)) and
      BackupStore.valid_digest?(sha) and valid_value?(type) and string_map?(metadata) and
      Enum.all?(attrs, &valid_attribute?/1) and
      length(blocks) == div(size + BackupStore.block_size() - 1, BackupStore.block_size()) and
      Enum.all?(blocks, &BackupStore.valid_digest?/1)
  end

  defp valid_file?(_), do: false

  defp encode_attribute(:system_headers, headers) when is_list(headers) do
    Enum.map(headers, fn
      {name, value} -> [name, value]
      _ -> nil
    end)
  end

  defp encode_attribute(_, value), do: value
  defp decode_attribute(:system_headers, headers), do: Enum.map(headers, &List.to_tuple/1)
  defp decode_attribute(_, value), do: value

  defp valid_attribute?({"system_headers", headers}) do
    is_list(headers) and
      Enum.all?(headers, fn
        [key, value]
        when key in ~w(content-encoding cache-control content-disposition content-language expires) ->
          valid_value?(value)

        _ ->
          false
      end)
  end

  defp valid_attribute?({"tags", value}),
    do: is_map(value) and match?({:ok, _}, Tags.validate(value))

  defp valid_attribute?({name, value}) do
    name in Enum.map(@attributes, &Atom.to_string/1) and (is_nil(value) or valid_value?(value))
  end

  defp string_map?(map) do
    is_map(map) and
      Enum.all?(map, fn {key, value} -> valid_value?(key) and valid_value?(value) end)
  end

  defp valid_value?(value),
    do: is_binary(value) and not String.contains?(value, ["\r", "\n", <<0>>])
end
