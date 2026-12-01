defmodule GSMLG.GaoKnowledge.MixProject do
  use Mix.Project

  def project do
    [
      app: :gsmlg_gao_knowledge,
      version: "5.13.15",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: [
        {:gsmlg, in_umbrella: true},
        {:gsmlg_storage, in_umbrella: true},
        {:gsmlg_gao_note, in_umbrella: true},
        {:backplane_mcp_protocol, "~> 1.10.60"},
        {:backplane_schema, "~> 1.10.60"},
        {:formata, "~> 0.3.5"},
        {:jason, "~> 1.4"},
        {:mdex, "~> 0.14"},
        {:plug, "~> 1.20"},
        {:plug_crypto, "~> 2.1"}
      ]
    ]
  end

  def application do
    [mod: {GSMLG.GaoKnowledge.Application, []}, extra_applications: [:crypto, :logger]]
  end
end
