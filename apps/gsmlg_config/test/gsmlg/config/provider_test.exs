defmodule GSMLG.Config.ProviderTest do
  use ExUnit.Case, async: false

  alias GSMLG.Config.{Provider, Transforms}

  setup do
    directory =
      Path.join(System.tmp_dir!(), "gsmlg-config-provider-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    %{path: Path.join(directory, "config.toml")}
  end

  test "release paths resolve at load time and merge application configuration", %{path: path} do
    variable = "GSMLG_CONFIG_PROVIDER_TEST_PATH"
    previous = System.get_env(variable)
    System.delete_env(variable)

    on_exit(fn ->
      if previous, do: System.put_env(variable, previous), else: System.delete_env(variable)
    end)

    opts = Provider.init(path: {:system, variable, ""}, transforms: [Transforms.TypeCoercion])

    File.write!(path, """
    ignored = "root scalar"
    [gsmlg_commander]
    enabled = true
    [gsmlg_commander.server]
    port = "4110"
    servers = [{port = "4111", started = 2024-01-01T00:00:00Z}]
    """)

    System.put_env(variable, path)

    loaded = Provider.load([gsmlg_commander: [existing: true, server: [host: "localhost"]]], opts)

    assert loaded[:gsmlg_commander][:enabled]
    assert loaded[:gsmlg_commander][:existing]
    assert loaded[:gsmlg_commander][:server][:host] == "localhost"
    assert loaded[:gsmlg_commander][:server][:port] == 4110

    assert loaded[:gsmlg_commander][:server][:servers] == [
             %{port: 4111, started: ~U[2024-01-01 00:00:00Z]}
           ]

    refute Keyword.has_key?(loaded, :ignored)
  end

  test "unreadable or invalid release configuration fails startup", %{path: path} do
    assert_raise ArgumentError, ~r/Failed to load TOML configuration/, fn ->
      Provider.load([], Provider.init(path: path))
    end

    File.write!(path, "broken = [")

    assert_raise ArgumentError, ~r/Failed to load TOML configuration/, fn ->
      Provider.load([], Provider.init(path: path))
    end
  end
end
