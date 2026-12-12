defmodule GSMLG.Logger.Case do
  @moduledoc false
  use ExUnit.CaseTemplate
  import ExUnit.CaptureIO

  using _ do
    quote do
      import GSMLG.Logger.Case
    end
  end

  def capture_log(level \\ :debug, fun) do
    Logger.configure(level: level)

    capture_io(:user, fn ->
      fun.()
      Logger.flush()
    end)
  after
    Logger.configure(level: :debug)
  end

  def decode_or_print_error(data) do
    try do
      Jason.decode!(data)
    rescue
      _reason ->
        IO.puts(data)
        flunk("Failed to decode JSON")
    end
  end

  def assert_process_exception(message) do
    node_suffix = if Node.alive?(), do: " on node #{inspect(node())}", else: ""

    assert message =~
             ~r/\AProcess #PID<\d+\.\d+\.\d+>#{Regex.escape(node_suffix)} raised an exception/
  end
end
