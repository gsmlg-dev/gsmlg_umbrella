defmodule GSMLG.GaoKnowledge.OperatorTest do
  use ExUnit.Case, async: true

  alias GSMLG.GaoKnowledge.Operator

  test "retired legacy migration commands are unavailable" do
    for args <- [
          ["plan", "bundle"],
          ["plan", "bundle", "--paths", "paths.json"],
          ["freeze", "bundle", "--protected-storage"],
          ["freeze", "bundle", "--protected-storage", "--paths", "paths.json"],
          ["copy", "run-id", "--protected-storage"],
          ["verify", "run-id", "--protected-storage"],
          ["cutover", "run-id", "--protected-storage"],
          ["replan", "run-id", "bundle", "--protected-storage"],
          ["abort-before-copy", "bundle"]
        ] do
      assert {:error, :invalid_command} = Operator.run(args)
    end
  end
end
