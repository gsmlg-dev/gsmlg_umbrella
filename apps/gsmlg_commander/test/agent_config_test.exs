defmodule GSMLG.Commander.AgentConfigTest do
  use ExUnit.Case, async: false

  alias GSMLG.Commander.Agent.Config

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "gsmlg-agent-config-#{System.unique_integer([:positive])}.toml"
      )

    on_exit(fn -> File.rm(path) end)
    %{path: path}
  end

  test "agent loads Formata TOML with its configuration defaults", %{path: path} do
    File.write!(path, """
    [agent]
    id = "formata-agent"
    [connection]
    heartbeat_interval = 45
    [security]
    allowed_shells = ["/bin/sh"]
    """)

    assert {:ok, config} = Config.load(path: path, validate: false)
    assert config.agent.id == "formata-agent"
    assert config.connection.heartbeat_interval == 45
    assert config.security.allowed_shells == ["/bin/sh"]
    assert config.connection.reconnect_max_delay == 60
  end

  test "invalid agent TOML returns the parser error", %{path: path} do
    File.write!(path, "broken = [")

    assert {:error, {:toml_parse_error, [%Formata.Error{kind: :parse, code: :syntax}]}} =
             Config.load(path: path, validate: false)
  end
end
