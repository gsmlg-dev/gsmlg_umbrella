defmodule GSMLG.Config.GaoKnowledgeConfigTest do
  use ExUnit.Case, async: true

  alias GSMLG.Config.Schema

  test "requires persistent storage, dedicated bucket opt-in and an explicit bundle" do
    assert {:error, _} = Schema.validate_section(:gao_knowledge, %{enabled: true})

    settings = %{
      enabled: true,
      data_root: "/var/lib/gao-knowledge",
      bundles: [%{id: "team", bucket: "gao-team", prefix: "docs/"}]
    }

    assert {:error, _} = Schema.validate_section(:gao_knowledge, settings)

    assert {:ok, config} =
             Schema.validate_section(
               :gao_knowledge,
               Map.put(settings, :namespace_policy, "dedicated-bucket")
             )

    assert config.bundles == [%{id: "team", bucket: "gao-team", prefix: "docs/"}]
    assert config.listener_ip == "127.0.0.1"
  end

  test "rejects aliased prefixes, overlapping bundles and repeated identities" do
    for bundles <- [
          [%{id: "a", bucket: "gao-team", prefix: "a/../b/"}],
          [%{id: "a", bucket: "gao-team", prefix: "a//"}],
          [%{id: "a", bucket: "gao-team", prefix: "a"}],
          [%{id: "a", bucket: "gao-team"}, %{id: "b", bucket: "gao-team", prefix: "docs/"}],
          [%{id: "a", bucket: "gao-team"}, %{id: "a", bucket: "gao-other"}]
        ] do
      assert {:error, _} = Schema.validate_section(:gao_knowledge, %{bundles: bundles})
    end
  end

  test "keeps regular startup disabled and validates listener bounds" do
    assert {:ok, %{enabled: false, bundles: []}} = Schema.validate_section(:gao_knowledge, %{})
    assert {:error, _} = Schema.validate_section(:gao_knowledge, %{listener_port: 65_536})
    assert {:error, _} = Schema.validate_section(:gao_knowledge, %{listener_ip: "host.example"})
  end
end
