defmodule GSMLG.GaoKnowledge.MixProject do
  use Mix.Project

  def project do
    [
      app: :gsmlg_gao_knowledge,
      version: "5.13.12",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: [
        {:gsmlg, in_umbrella: true},
        {:gsmlg_storage, in_umbrella: true},
        {:backplane_mcp_protocol, "~> 1.10"},
        {:backplane_schema, "~> 1.10"},
        {:formata, "~> 0.4"},
        {:jason, "~> 1.4"},
        {:tesla, "~> 1.23"},
        {:mdex, "~> 0.16"},
        {:mdex_native, "~> 0.5"},
        {:plug, "~> 1.21"},
        {:plug_crypto, "~> 2.2"}
      ]
    ]
  end

  def application do
    [mod: {GSMLG.GaoKnowledge.Application, []}, extra_applications: [:crypto, :logger]]
  end
end
