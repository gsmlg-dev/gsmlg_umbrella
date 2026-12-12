[path] = System.argv()
directory = Path.dirname(path)
File.mkdir_p!(directory)
File.chmod!(directory, 0o700)

unless File.exists?(path) do
  temporary = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  try do
    File.open!(temporary, [:write, :exclusive], fn file ->
      File.chmod!(temporary, 0o600)
      :ok = IO.binwrite(file, Base.encode64(:crypto.strong_rand_bytes(32)) <> "\n")
      :ok = :file.sync(file)
    end)

    case File.ln(temporary, path) do
      :ok -> :ok
      {:error, :eexist} -> :ok
      {:error, reason} -> raise "Cannot preserve the local ESS key: #{inspect(reason)}"
    end
  after
    File.rm(temporary)
  end
end

key = path |> File.read!() |> String.trim()

case Base.decode64(key) do
  {:ok, <<_::256>>} ->
    File.chmod!(path, 0o600)
    IO.write(key)

  _ ->
    raise "The existing local ESS key must contain a base64-encoded 32-byte key"
end
