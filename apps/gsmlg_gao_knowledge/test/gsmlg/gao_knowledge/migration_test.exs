defmodule GSMLG.GaoKnowledge.MigrationTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias GSMLG.GaoKnowledge.{Bundle, Migration}
  alias GSMLG.GaoKnowledge.Migration.Plan
  alias GSMLG.GaoKnowledge.State
  alias GSMLG.GaoNote.LegacyAccess
  alias GSMLG.GaoNote.{Note, Sync}
  alias GSMLG.Repo

  @note_id "76687c03-8a01-4516-a4e5-dd74ae526161"
  @path "notes/" <> @note_id <> ".md"

  defmodule SourceFixture do
    def snapshot(opts), do: {:ok, Agent.get(Keyword.fetch!(opts, :fixture), & &1.source)}
    def bytes(snapshot, _asset), do: {:ok, snapshot.file_bytes}
  end

  defmodule TargetFixture do
    def capture(bundle, opts) do
      {:ok,
       %{
         fixture: Keyword.fetch!(opts, :fixture),
         bundle: bundle,
         identity: %{
           "bundle" => bundle,
           "bucket" => "pool",
           "prefix" => bundle <> "/",
           "generation" => "test",
           "backend" => Bundle.backend_identity(bundle)
         }
       }}
    end

    def preflight(context, paths) do
      GSMLG.GaoKnowledge.Archive.preflight_paths(paths, inventory(context))
    end

    def validate_namespace(context),
      do: GSMLG.GaoKnowledge.Archive.validate_paths(inventory(context))

    defp inventory(%{fixture: fixture, bundle: bundle}) do
      Agent.get(fixture, fn state ->
        for {{^bundle, path}, _object} <- state.objects, do: path
      end)
    end

    def read(%{fixture: fixture, bundle: bundle}, path) do
      case Agent.get(fixture, &Map.get(&1.objects, {bundle, path})) do
        nil -> {:error, :not_found}
        object -> {:ok, Map.drop(object, ["bytes"])}
      end
    end

    def prepare(%{bundle: bundle}, path, _bytes, _mime, operation_id),
      do: {:ok, %{path: {bundle, path}, timestamp: System.unique_integer(), id: operation_id}}

    def commit(%{fixture: fixture}, operation, bytes) do
      Agent.get_and_update(fixture, fn state ->
        cond do
          Map.has_key?(state.operations, operation.id) ->
            {recorded, receipt} = state.operations[operation.id]
            true = recorded == operation
            {{:ok, receipt}, state}

          Map.has_key?(state.objects, operation.path) ->
            {{:error, :revision_conflict}, state}

          true ->
            record(state, operation, bytes)
        end
      end)
    end

    defp record(state, operation, bytes) do
      revision = map_size(state.operations) + 1
      receipt = %{head_revision: revision, version_id: "null"}

      object = %{
        "revision" => revision,
        "version" => "null",
        "digest" => Plan.digest(bytes),
        "bytes" => bytes
      }

      loss = state.lose_response

      next = %{
        state
        | operations: Map.put(state.operations, operation.id, {operation, receipt}),
          objects: Map.put(state.objects, operation.path, object),
          lose_response: false
      }

      result = if loss, do: {:error, :operation_pending}, else: {:ok, receipt}
      {result, next}
    end
  end

  setup do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    previous_config = Application.get_env(:gsmlg_gao_knowledge, :settings)

    Application.put_env(:gsmlg_gao_knowledge, :settings, %{
      enabled: true,
      data_root: System.tmp_dir!(),
      bundles: [%{id: "bundle", bucket: "pool", prefix: "bundle/"}]
    })

    on_exit(fn ->
      if previous_config,
        do: Application.put_env(:gsmlg_gao_knowledge, :settings, previous_config),
        else: Application.delete_env(:gsmlg_gao_knowledge, :settings)
    end)

    fixture =
      start_supervised!(
        {Agent,
         fn ->
           %{
             objects: %{},
             operations: %{},
             lose_response: false,
             source: source_fixture()
           }
         end}
      )

    %{
      fixture: fixture,
      opts: [
        source: SourceFixture,
        target: TargetFixture,
        fixture: fixture,
        protected_storage: true
      ]
    }
  end

  test "database fence keeps legacy note updates and sync writes blocked through cutover", %{
    opts: opts
  } do
    # This bypasses domain guards to simulate an older app binary.
    Repo.insert!(%Note{id: @note_id, title: "Legacy note", content: "Body"})
    Sync.Store.put("member", "historical", %{"test" => true})
    assert Migration.legacy_mode() == :legacy
    assert {:ok, run} = Migration.freeze("bundle", opts)
    assert Migration.legacy_mode() == :frozen
    assert Migration.active_bundle() == nil
    assert {:error, :legacy_migration_in_progress} = LegacyAccess.sync_allowed()

    assert {:error, :legacy_migration_in_progress} =
             GSMLG.GaoNote.create_note(
               %{title: "Old writer", content: "Blocked", attachments: []},
               %{id: "writer"}
             )

    assert %Plug.Conn{status: 503, halted: true} =
             LegacyAccess.call(Plug.Test.conn(:post, "/"), [])

    assert %{phase: "frozen", counts: %{"pending" => 3}} = Migration.status()

    assert {:error, %Postgrex.Error{postgres: %{code: :object_not_in_prerequisite_state}}} =
             Repo.query("UPDATE gao_notes SET title = 'old writer'", [], mode: :savepoint)

    assert {:error, %Postgrex.Error{postgres: %{code: :object_not_in_prerequisite_state}}} =
             Repo.query("DELETE FROM gao_note_sync_records WHERE kind = 'member'", [],
               mode: :savepoint
             )

    # Storage cleanup issues this even when the file has no sync leases.
    assert {:ok, %Postgrex.Result{num_rows: 0}} =
             Repo.query("DELETE FROM gao_note_sync_records WHERE kind = 'lease'")

    assert {:ok, %{copied: 3}} = Migration.copy(run.id, opts)
    assert {:ok, %{state: "cutover"}} = Migration.cutover(run.id, opts)
    assert Migration.legacy_mode() == :cutover
    assert Migration.active_bundle() == "bundle"
    assert {:error, :legacy_sync_incompatible} = LegacyAccess.sync_allowed()

    assert %Plug.Conn{status: 409, halted: true} =
             LegacyAccess.call(Plug.Test.conn(:post, "/"), [])

    assert %{phase: "cutover", counts: %{"copied" => 3}} = Migration.status()

    assert {:ok, %{path: @path}} = Migration.lookup("bundle", :note_api, @note_id)

    assert {:ok, %{path: "notes/" <> @note_id <> "/asset.dat"}} =
             Migration.lookup("bundle", :attachment_api, {@note_id, "file-api-id"})

    projection = add_projection(@path, "Current migrated concept")
    add_projection("private.md", "New private concept")

    assert {:ok, [%{path: @path, title: "Current migrated concept"}]} =
             Migration.Compatibility.list_notes("bundle", %{"query" => "concept"}, 10)

    Repo.update!(Ecto.Changeset.change(projection, bucket_generation: "recreated"))
    assert {:ok, []} = Migration.Compatibility.list_notes("bundle", %{}, 10)

    assert {:error, %Postgrex.Error{postgres: %{code: :object_not_in_prerequisite_state}}} =
             Repo.query("UPDATE gao_notes SET title = 'after cutover'", [], mode: :savepoint)
  end

  test "resumes a lost create response with the same persisted intent", %{
    fixture: fixture,
    opts: opts
  } do
    assert {:ok, run} = Migration.freeze("bundle", opts)
    Agent.update(fixture, &%{&1 | lose_response: true})

    assert {:error, {:migration_item, "note", @note_id, :operation_pending}} =
             Migration.copy(run.id, opts)

    assert map_size(Agent.get(fixture, & &1.operations)) == 1

    assert {:ok, %{copied: 3}} = Migration.copy(run.id, opts)
    assert {:ok, %{state: "verified"}} = Migration.verify(run.id, opts)
    assert {:ok, %{copied: 3}} = Migration.copy(run.id, opts)
    assert map_size(Agent.get(fixture, & &1.operations)) == 3

    assert Agent.get(
             fixture,
             &get_in(&1.objects, [{"bundle", "notes/" <> @note_id <> "/asset.dat"}, "bytes"])
           ) ==
             <<0, 127, 255>>
  end

  test "requires a new plan after source change and detects same-content target replacement", %{
    fixture: fixture,
    opts: opts
  } do
    assert {:ok, run} = Migration.freeze("bundle", opts)
    assert {:ok, %{copied: 3}} = Migration.copy(run.id, opts)

    Agent.update(fixture, &put_in(&1.objects[{"bundle", @path}]["revision"], 100))

    assert {:error, {:migration_item, "note", @note_id, :migration_target_revision_mismatch}} =
             Migration.verify(run.id, opts)

    Agent.update(fixture, &put_in(&1.source.history, %{"changed" => true}))
    assert {:error, :source_checkpoint_changed} = Migration.copy(run.id, opts)
    assert {:error, :migration_copy_already_attempted} = Migration.abort_before_copy("bundle")

    assert {:error, :migration_target_overlap} = Migration.replan(run.id, "bundle", opts)
    assert {:ok, replacement} = Migration.replan(run.id, "replacement", opts)
    assert {:error, :migration_run_not_current} = Migration.copy(run.id, opts)
    assert {:ok, %{copied: 3}} = Migration.copy(replacement.id, opts)
    assert %{target_bundle: "replacement", legacy_mode: :frozen} = Migration.status()
    assert map_size(Agent.get(fixture, & &1.objects)) == 6
  end

  test "refuses freezing while sync has valid leases or object restrictions are unconfirmed", %{
    opts: opts
  } do
    assert {:error, :storage_protection_required} =
             Migration.freeze("bundle", Keyword.delete(opts, :protected_storage))

    Sync.Store.put("lease", "test", %{"expires_at" => System.system_time(:millisecond) + 60_000})
    assert {:error, :active_sync_leases} = Migration.freeze("bundle", opts)
    assert Migration.legacy_mode() == :legacy

    Sync.Store.delete("lease", "test")
    assert {:ok, _run} = Migration.freeze("bundle", opts)
    assert {:ok, :legacy} = Migration.abort_before_copy("bundle")
    assert Migration.legacy_mode() == :legacy
  end

  defp source_fixture do
    bytes = <<0, 127, 255>>

    %{
      source_identity: "source-backend",
      history: %{},
      labels: [],
      categories: [],
      file_bytes: bytes,
      notes: [
        %{
          "id" => @note_id,
          "api_id" => @note_id,
          "title" => "Legacy note",
          "content" => "[bytes](./asset.dat)",
          "deleted_at" => nil,
          "labels" => []
        }
      ],
      attachments: [
        %{
          "id" => "foreign-id",
          "api_id" => "file-api-id",
          "note_id" => @note_id,
          "storage_file_id" => "storage-id",
          "original_path" => "./asset.dat",
          "original_key" => "legacy-key",
          "mime" => "application/octet-stream",
          "byte_size" => 3,
          "digest" => Plan.digest(bytes)
        }
      ]
    }
  end

  defp add_projection(path, title) do
    Repo.insert!(%State.File{
      bundle: "bundle",
      backend_id: Bundle.backend_identity("bundle"),
      bucket_generation: "test",
      object_key: path,
      path: path,
      revision: "fixture",
      digest: Plan.digest(title),
      size: byte_size(title),
      kind: "concept",
      title: title
    })
  end
end
