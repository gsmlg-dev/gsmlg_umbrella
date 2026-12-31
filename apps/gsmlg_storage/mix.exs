defmodule GSMLG.Storage.MixProject do
  use Mix.Project

  def project do
    [
      app: :gsmlg_storage,
      version: "5.13.12",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  def application do
    [
      mod: {GSMLG.Storage.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    ess = Path.expand("../../.ess-source/apps", __DIR__)

    [
      {:gsmlg, in_umbrella: true},
      {:ex_storage_service,
       path: Path.join(ess, "ex_storage_service"), override: true, runtime: false},
      {:ex_storage_service_s3, path: Path.join(ess, "ex_storage_service_s3"), runtime: false},
      {:ex_storage_service_sdk, "~> 0.10"},
      {:vix, "~> 0.46"},
      {:gaoxy_http, "~> 0.16 and >= 0.16.12"},
      # Independent oracles for wire-level S3 signature and XML assertions.
      {:aws_signature, "~> 0.4", only: :test},
      {:sweet_xml, "~> 0.7", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp aliases do
    [
      lint: ["credo --strict", "dialyzer"]
    ]
  end
end
