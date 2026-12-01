defmodule Mix.Tasks.GaoKnowledge do
  use Mix.Task

  @shortdoc "Operate on Gao Knowledge bundles in a local development environment"

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")

    case GSMLG.GaoKnowledge.Operator.run(args) do
      {:ok, result} -> Mix.shell().info(inspect(result, limit: :infinity, pretty: true))
      {:error, reason} -> Mix.raise(inspect(reason, limit: 100, pretty: true))
    end
  end
end
