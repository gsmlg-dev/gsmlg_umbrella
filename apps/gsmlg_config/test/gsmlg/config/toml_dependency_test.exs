defmodule GSMLG.Config.TomlDependencyTest do
  use ExUnit.Case, async: true

  alias GSMLG.Config.TOML

  test "Formata supplies TOML decoding while configuration retains atom keys" do
    assert :ok = Application.ensure_loaded(:formata)
    assert {:ok, :formata} = :application.get_application(Formata.Codec.TOML)

    assert {:ok, %{service: %{enabled: true}}} = TOML.decode("[service]\nenabled = true\n")
  end

  test "nested arrays and date-time values preserve their configuration types" do
    assert {:ok,
            %{
              empty: [%{}, %{}],
              dates: [~N[1979-05-27 07:32:00], ~D[2006-06-01]],
              stamp: ~U[1979-05-27 15:32:00Z],
              true: %{false: false},
              servers: [%{options: [%{port: 4110}]}]
            }} =
             TOML.decode("""
             dates = [1979-05-27T07:32:00, 2006-06-01]
             stamp = 1979-05-27T07:32:00-08:00
             servers = [{options = [{port = 4110}]}]
             [[empty]]
             [[empty]]
             [true]
             false = false
             """)
  end

  test "invalid configuration returns Formata parse errors" do
    assert {:error, [%Formata.Error{kind: :parse, code: :syntax} = error]} =
             TOML.decode(~s(broken = ["private-test-value"))

    refute inspect(error) =~ "private-test-value"
  end
end
