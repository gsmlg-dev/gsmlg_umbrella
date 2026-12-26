defmodule GSMLG.AdminWeb.GaoKnowledgeFixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias GSMLG.GaoKnowledge.{Bundle, Reconciler}

  def knowledge_bundle do
    assert %{enabled: true} = settings = Bundle.settings()
    :ok = :sys.suspend(Reconciler)

    on_exit(fn ->
      Application.put_env(:gsmlg_gao_knowledge, :settings, settings)
      :sys.resume(Reconciler)
    end)

    bucket = "knowledge-test-#{Ecto.UUID.generate()}"
    assert :ok = ExStorageService.Metadata.create_bucket(bucket)

    assert :ok =
             ExStorageService.Metadata.FilesystemNamespace.enable(bucket, directories: ["docs"])

    Application.put_env(:gsmlg_gao_knowledge, :settings, %{
      settings
      | bundles: [%{id: bucket, bucket: bucket, prefix: "docs/"}]
    })

    bucket
  end

  def scan(bucket) do
    assert {:ok, :more} = Reconciler.step(bucket, force: true)
    assert {:ok, :idle} = Reconciler.step(bucket)
  end
end
