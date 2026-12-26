defmodule GSMLG.GaoKnowledge.State do
  @moduledoc false

  defmodule File do
    use Ecto.Schema

    schema "gao_knowledge_files" do
      field(:bundle, :string)
      field(:backend_id, :string)
      field(:bucket_generation, :string)
      field(:object_key, :binary)
      field(:path, :string)
      field(:revision, :string)
      field(:projection_version, :integer, default: 0)
      field(:seen_in, Ecto.UUID)
      field(:size, :integer)
      field(:digest, :string)
      field(:mime, :string)
      field(:kind, :string)
      field(:title, :string)
      field(:body, :string)
      field(:metadata, :map)
      field(:diagnostics, {:array, :map})
      field(:deleted, :boolean, default: false)
      timestamps(type: :utc_datetime_usec)
    end
  end

  defmodule Link do
    use Ecto.Schema

    schema "gao_knowledge_links" do
      field(:file_id, :id)
      field(:position, :integer)
      field(:revision, :string)
      field(:target_path, :string)
      field(:reference, :map)
    end
  end

  defmodule Operation do
    use Ecto.Schema

    @primary_key {:id, Ecto.UUID, autogenerate: false}
    schema "gao_knowledge_operations" do
      field(:bundle, :string)
      field(:actor, :string)
      field(:request_id, :string)
      field(:object_key, :binary)
      field(:fingerprint, :binary)
      field(:intent, :binary)
      field(:result, :map)
      field(:refresh, :boolean, default: false)
      timestamps(type: :utc_datetime_usec)
    end
  end

  defmodule Index do
    use Ecto.Schema

    @primary_key {:file_id, :id, autogenerate: false}
    schema "gao_knowledge_index_states" do
      field(:external_id, Ecto.UUID)
      field(:desired_revision, :string)
      field(:indexed_revision, :string)
      field(:status, :string)
      field(:profile, :string)
      field(:requested_at, :utc_datetime_usec)
      field(:next_attempt_at, :utc_datetime_usec)
      field(:error, :string)
    end
  end

  defmodule Change do
    use Ecto.Schema

    schema "gao_knowledge_changes" do
      field(:bundle, :string)
      field(:path, :string)
      field(:operation_id, :string)
      field(:head_revision, :integer)
      field(:version_id, :string)
      field(:digest, :string)
      field(:size, :integer)
    end
  end

  defmodule Scan do
    use Ecto.Schema

    @primary_key {:bundle, :string, autogenerate: false}
    schema "gao_knowledge_scans" do
      field(:identity, :string)
      field(:scan_id, Ecto.UUID)
      field(:scan_signature, :string)
      field(:sync_epoch, Ecto.UUID)
      field(:cursor, :string)
      field(:phase, :string, default: "idle")
      field(:completed_at, :utc_datetime_usec)
      field(:error, :string)
      timestamps(type: :utc_datetime_usec)
    end
  end
end
