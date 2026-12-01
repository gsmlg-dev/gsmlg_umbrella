defmodule GSMLG.GaoKnowledge.Migration.Source do
  @moduledoc false

  import Ecto.Query

  alias GSMLG.GaoKnowledge.Migration.Plan
  alias GSMLG.GaoNote.{Attachment, CategorySetting, Label, LabelSetting, Log, Note}
  alias GSMLG.GaoNote.Sync.{Peer, Pin, Record}
  alias GSMLG.Repo
  alias GSMLG.Storage.{Catalog, S3Client}

  def snapshot(_opts) do
    with {:ok, backend} <- S3Client.capture_backend(),
         {:ok, rows} <- snapshot_rows() do
      attachments =
        Enum.map(rows.attachments, &inventory_attachment(&1, backend))

      {:ok,
       rows
       |> Map.put(:attachments, attachments)
       |> Map.put(:source_identity, backend.id)
       |> Map.put(:backend, backend)}
    end
  end

  def bytes(%{backend: backend}, %{"original_key" => key, "byte_size" => size, "digest" => digest}) do
    with {:ok, bytes} <- read(backend, key),
         true <- byte_size(bytes) == size and Plan.digest(bytes) == digest do
      {:ok, bytes}
    else
      false -> {:error, :source_checkpoint_changed}
      {:error, _} = error -> error
    end
  end

  defp snapshot_rows do
    Repo.transact(
      fn ->
        Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")

        settings = rows(LabelSetting, [:name, :id])
        settings_by_id = Map.new(settings, &{&1["id"], &1})

        labels =
          Label
          |> rows([:note_id, :label_setting_id])
          |> Enum.group_by(& &1["note_id"], fn label ->
            setting = Map.fetch!(settings_by_id, label["label_setting_id"])

            label
            |> Map.delete("note_id")
            |> Map.put("key", setting["name"])
            |> Map.put("value_type", setting["value_type"])
          end)

        notes =
          Note
          |> rows([:id])
          |> Enum.map(fn note ->
            note
            |> Map.put("api_id", note["id"])
            |> Map.put("labels", Map.get(labels, note["id"], []))
          end)

        {:ok,
         %{
           notes: notes,
           attachments: rows(Attachment, [:id]),
           labels: settings,
           categories: rows(CategorySetting, [:position]),
           history: %{
             "audit" => summarize(rows(Log, [:id])),
             "sync_peers" => summarize(rows(Peer, [:id])),
             "sync_records" => summarize(rows(Record, [:id])),
             "sync_pins" => summarize(rows(Pin, [:owner_id, :storage_file_id]))
           }
         }}
      end,
      timeout: 60_000
    )
  end

  defp rows(schema, fields) do
    Repo.all(from(row in schema, order_by: ^fields))
    |> Enum.map(&serialize/1)
  end

  defp serialize(%schema{} = row) do
    schema.__schema__(:fields)
    |> Enum.reject(&(&1 in schema.__schema__(:virtual_fields)))
    |> Map.new(&{Atom.to_string(&1), serialize_field(Map.fetch!(row, &1))})
  end

  defp serialize_field(%DateTime{} = timestamp), do: DateTime.to_iso8601(timestamp)
  defp serialize_field(value), do: value

  defp summarize(rows), do: %{"count" => length(rows), "digest" => Plan.fingerprint(rows)}

  defp inventory_attachment(attachment, backend) do
    base =
      attachment
      |> Map.put("original_path", attachment["path"])
      |> Map.delete("path")

    with {:ok, file} <- catalog_file(attachment["storage_file_id"], backend) do
      manifest =
        base
        |> Map.put("original_key", file.s3_key)
        |> Map.put("byte_size", file.size)
        |> Map.put("storage_manifest", serialize(file))

      case inspect_bytes(file, backend) do
        {:ok, digest, head} -> Map.merge(manifest, %{"digest" => digest, "source_head" => head})
        {:error, code} -> Map.put(manifest, "error", Atom.to_string(code))
      end
    else
      {:error, code} -> Map.put(base, "error", Atom.to_string(code))
    end
  end

  defp inspect_bytes(%{status: "active"} = file, backend) do
    with {:ok, head} <- head(backend, file.s3_key),
         {:ok, bytes} <- read(backend, file.s3_key),
         digest <- Plan.digest(bytes),
         true <-
           byte_size(bytes) == file.size and (is_nil(file.checksum) or file.checksum == digest),
         {:ok, ^head} <- head(backend, file.s3_key) do
      {:ok, digest, head}
    else
      false -> {:error, :legacy_digest_mismatch}
      {:ok, _changed} -> {:error, :legacy_source_changed_during_read}
      {:error, _} = error -> error
    end
  end

  defp inspect_bytes(_ineligible, _backend), do: {:error, :legacy_storage_not_active}

  defp catalog_file(id, backend) do
    case Catalog.fetch(id, backend: backend) do
      {:ok, file} -> {:ok, file}
      {:error, :not_found} -> {:error, :missing_storage_manifest}
      {:error, _reason} -> {:error, :legacy_manifest_unavailable}
    end
  end

  defp read(backend, key) do
    case S3Client.get_object(backend, key) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, %ExStorageServiceSdk.Error{http_status: 404}} -> {:error, :missing_bytes}
      {:error, _reason} -> {:error, :legacy_bytes_unavailable}
    end
  end

  defp head(backend, key) do
    case S3Client.head_object(backend, key) do
      {:ok, head} -> {:ok, head}
      {:error, %ExStorageServiceSdk.Error{http_status: 404}} -> {:error, :missing_bytes}
      {:error, _reason} -> {:error, :legacy_bytes_unavailable}
    end
  end
end
