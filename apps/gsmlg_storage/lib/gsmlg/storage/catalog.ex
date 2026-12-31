defmodule GSMLG.Storage.Catalog do
  @moduledoc "Durable S3 manifests for managed object identities and upload recovery."

  alias GSMLG.Storage.{S3Client, StorageFile}

  @prefix ".gsmlg-storage/objects/"
  @fields ~w(id tenant type filename s3_key content_type size checksum metadata variants variant_skip status uploaded_by inserted_at updated_at)a

  def internal_key?(key), do: String.starts_with?(key, ".gsmlg-storage/")

  def save(%StorageFile{} = file, opts \\ []) do
    now = DateTime.utc_now()
    create? = opts[:create_only] == true and is_nil(file.id) and file.status == "processing"

    file = %{
      file
      | id: file.id || Ecto.UUID.generate(),
        inserted_at: file.inserted_at || now,
        updated_at: file.updated_at || now
    }

    attrs = Map.take(file, @fields)

    with {:ok, _} <- Ecto.UUID.cast(file.id),
         {:ok, _validated} <-
           file |> StorageFile.changeset(attrs) |> Ecto.Changeset.apply_action(:insert),
         :ok <- validate_variants(file.variants),
         {:ok, backend} <- backend(opts),
         :ok <- same_backend(file, backend),
         data <- encode(file),
         :ok <- put_manifest(client(opts), backend, key(file.id), data, create?) do
      {:ok, %{file | backend_id: backend.id}}
    else
      :error -> {:error, :invalid_id}
      {:error, _} = error -> error
    end
  end

  # If a response was lost, a previous generation can have the same UUID,
  # key, checksum and even status. Only the exact attempted bytes establish
  # success, including the claim, timestamps and caller metadata.
  defp put_manifest(S3Client, backend, key, data, true),
    do: S3Client.create_manifest(backend, key, data)

  defp put_manifest(client, backend, key, data, _) do
    result = client.put_object(backend, key, data, "application/json")

    S3Client.confirm_write(result, :manifest, fn ->
      manifest_matches?(client, backend, key, data)
    end)
  end

  defp manifest_matches?(client, backend, key, data) do
    read =
      if client == S3Client do
        S3Client.confirm_manifest(backend, key)
      else
        client.get_object(backend, key)
      end

    read == {:ok, data}
  catch
    _, _ -> false
  end

  def update(%Ecto.Changeset{} = changeset, opts \\ []) do
    with {:ok, file} <- Ecto.Changeset.apply_action(changeset, :update),
         do: save(%{file | updated_at: DateTime.utc_now()}, opts)
  end

  def fetch(id, opts \\ []) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, backend} <- backend(opts),
         {:ok, data} <- read_manifest(client(opts), backend, key(id), opts[:cleanup]) do
      with {:ok, file} <- decode(data, id), do: {:ok, %{file | backend_id: backend.id}}
    else
      :error -> {:error, :invalid_id}
      {:error, %ExStorageServiceSdk.Error{http_status: 404}} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp read_manifest(S3Client, backend, key, true), do: S3Client.get_manifest(backend, key)
  defp read_manifest(S3Client, backend, key, _), do: S3Client.read_catalog_manifest(backend, key)
  defp read_manifest(client, backend, key, _), do: client.get_object(backend, key)

  @doc "Read an ordered page of manifest keys without loading any object bodies."
  def page(backend, after_key, limit) when limit in 1..1_000 do
    with {:ok, keys, more} <- client([]).list_keys(backend, @prefix, after_key, limit),
         true <- length(keys) <= limit and (keys != [] or not more),
         true <- ordered?(keys, after_key || "") do
      {:ok, keys, more}
    else
      {:error, _} = error -> error
      false -> {:error, :invalid_cleanup_page}
    end
  end

  defp ordered?([], _), do: true

  defp ordered?([@prefix <> _ = key | rest], previous)
       when byte_size(key) <= 1_024 and key > previous,
       do: ordered?(rest, key)

  defp ordered?(_, _), do: false

  @doc false
  def fetch_key(backend, @prefix <> <<id::binary-size(36), ".json">>) do
    case Ecto.UUID.cast(id) do
      {:ok, ^id} -> fetch(id, backend: backend, cleanup: true)
      _ -> {:error, :invalid_key}
    end
  end

  def fetch_key(_backend, _key), do: {:error, :invalid_key}

  def delete(%StorageFile{} = file, opts \\ []) do
    with {:ok, backend} <- backend(opts),
         :ok <- same_backend(file, backend),
         :ok <- client(opts).delete_object(backend, key(file.id)),
         do: {:ok, file}
  end

  def list(opts \\ []) do
    with {:ok, backend} <- backend(opts),
         {:ok, objects} <- client(opts).list_objects(backend) do
      objects
      |> Enum.filter(
        &(String.starts_with?(&1.key, @prefix) and String.ends_with?(&1.key, ".json"))
      )
      |> Enum.reduce_while({:ok, []}, fn object, {:ok, files} ->
        id = object.key |> String.replace_prefix(@prefix, "") |> String.trim_trailing(".json")

        case fetch(id, Keyword.put(opts, :backend, backend)) do
          {:ok, file} -> {:cont, {:ok, [file | files]}}
          {:error, :not_found} -> {:cont, {:ok, files}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, files} ->
          files =
            files
            |> Enum.reverse()
            |> Enum.filter(&(is_nil(opts[:status]) or &1.status == opts[:status]))

          {:ok, if(opts[:limit], do: Enum.take(files, opts[:limit]), else: files)}

        {:error, _} = error ->
          error
      end
    end
  end

  defp client(opts),
    do:
      Keyword.get(
        opts,
        :client,
        Application.get_env(:gsmlg_storage, :catalog_s3_client, S3Client)
      )

  defp backend(opts) do
    case Keyword.fetch(opts, :backend) do
      {:ok, backend} -> {:ok, backend}
      :error -> S3Client.capture_backend()
    end
  end

  defp key(id), do: @prefix <> id <> ".json"

  defp same_backend(%{backend_id: nil}, _backend), do: :ok
  defp same_backend(%{backend_id: id}, %{id: id}), do: :ok
  defp same_backend(_file, _backend), do: {:error, :backend_changed}

  defp encode(file) do
    file
    |> Map.take(@fields)
    |> Map.update!(:inserted_at, &DateTime.to_iso8601/1)
    |> Map.update!(:updated_at, &DateTime.to_iso8601/1)
    |> Map.put(:version, 1)
    |> JSON.encode!()
  end

  defp decode(data, id) do
    with {:ok, %{"id" => ^id, "version" => 1} = attrs} <- JSON.decode(data),
         {:ok, inserted_at, _} <- DateTime.from_iso8601(attrs["inserted_at"]),
         {:ok, updated_at, _} <- DateTime.from_iso8601(attrs["updated_at"]),
         attrs <- Map.new(@fields, &{&1, Map.get(attrs, Atom.to_string(&1))}),
         {:ok, file} <-
           StorageFile.changeset(%StorageFile{id: id}, attrs)
           |> Ecto.Changeset.apply_action(:insert),
         :ok <- validate_variants(file.variants) do
      {:ok, %{file | inserted_at: inserted_at, updated_at: updated_at}}
    else
      _ -> {:error, :invalid_storage_manifest}
    end
  rescue
    _ -> {:error, :invalid_storage_manifest}
  end

  defp validate_variants(nil), do: :ok

  defp validate_variants(variants) when is_map(variants) do
    valid =
      Enum.all?(variants, fn
        {name, %{"s3_key" => key}} when is_binary(name) and is_binary(key) and key != "" ->
          String.valid?(key)

        _ ->
          false
      end)

    if valid, do: :ok, else: {:error, :invalid_storage_manifest}
  end

  defp validate_variants(_variants), do: {:error, :invalid_storage_manifest}
end
