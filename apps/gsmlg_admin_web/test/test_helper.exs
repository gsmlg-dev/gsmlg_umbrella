ExUnit.start(exclude: [external: true])

# Only test-owned bundles have a sandbox owner. Keep the periodic scanner idle
# while ExUnit compiles tests and between fixtures, before enabling manual mode.
settings = GSMLG.GaoKnowledge.Bundle.settings()

if settings[:enabled] do
  Application.put_env(:gsmlg_gao_knowledge, :settings, %{settings | bundles: []})
  ExUnit.after_suite(fn _ -> Application.put_env(:gsmlg_gao_knowledge, :settings, settings) end)
end

Ecto.Adapters.SQL.Sandbox.mode(GSMLG.Repo, :manual)
