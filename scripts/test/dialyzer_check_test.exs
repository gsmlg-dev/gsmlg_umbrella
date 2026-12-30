Code.require_file("../lib/dialyzer_check.ex", __DIR__)
ExUnit.start()

defmodule GSMLG.DialyzerCheckTest do
  use ExUnit.Case, async: true

  alias GSMLG.DialyzerCheck

  @source """
  defmodule Sample do
    use Example
    @type result :: integer()
    @spec run(integer()) :: result()
    def run(value) when is_integer(value) do
      value + 1
    end
    defp run(a, b), do: a + b

    defmodule Nested do
      def run(value), do: value
    end
  end
  """
  @source_path "apps/demo/lib/sample.ex"
  @key "#{@source_path} Sample.run/1 call"

  setup do
    root = Path.join(System.tmp_dir!(), "dialyzer-check-#{System.unique_integer([:positive])}")
    path = Path.join(root, @source_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, @source)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, path: path}
  end

  test "keeps the declaration when code moves or the location format changes", %{
    root: root,
    path: path
  } do
    [original] = DialyzerCheck.warnings!(report(["lib/sample.ex:6:11:call"]), 2, root)
    assert original == {@key, "#{@source_path}:6"}
    File.write!(path, "\n\n" <> @source)
    [moved] = DialyzerCheck.warnings!(report(["#{path}:8:call"]), 2, root)
    assert DialyzerCheck.compare([moved], [@key]) == {[], []}
  end

  test "preserves multiplicity even when a different warning is fixed" do
    warning = {@key, "#{@source_path}:6"}
    assert DialyzerCheck.compare([warning, warning], [@key, "old"]) == {[warning], ["old"]}
    assert DialyzerCheck.compare([warning], [@key, @key]) == {[], [@key]}
  end

  test "rejects changed categories, arities and nested modules with the same total", %{root: root} do
    for header <- ["6:guard_fail", "8:call", "11:call"] do
      warnings = DialyzerCheck.warnings!(report(["lib/sample.ex:#{header}"]), 2, root)
      assert DialyzerCheck.compare(warnings, [@key]) == {warnings, [@key]}
    end
  end

  test "attributes generated code, types and contracts separately", %{root: root} do
    headers = for line <- 2..4, do: "#{@source_path}:#{line}:unknown_type"

    assert DialyzerCheck.warnings!(report(headers), 2, root) == [
             {"#{@source_path} Sample.<module> unknown_type", "#{@source_path}:2"},
             {"#{@source_path} Sample.@spec:run/1 unknown_type", "#{@source_path}:4"},
             {"#{@source_path} Sample.@type:result/0 unknown_type", "#{@source_path}:3"}
           ]
  end

  test "checks a successful empty report and bars process failures", %{root: root} do
    assert DialyzerCheck.warnings!(report([]), 0, root) == []

    for status <- [1, 2, 137] do
      assert_raise RuntimeError, fn -> DialyzerCheck.warnings!(report([]), status, root) end
    end

    for status <- [0, 1, 137] do
      assert_raise RuntimeError, fn ->
        DialyzerCheck.warnings!(report(["lib/sample.ex:6:call"]), status, root)
      end
    end
  end

  test "rejects malformed, truncated, skipped or inconsistent reports", %{root: root} do
    output = report(["lib/sample.ex:6:call"])

    for bad <- [
          String.replace(output, "Skipped: 0", "Skipped: 1"),
          String.replace(output, "Total errors: 1", "Total errors: 2"),
          String.replace(output, "done (warnings were emitted)", ""),
          String.replace(output, String.duplicate("_", 80), ""),
          String.replace(output, "6:call", "unknown:call"),
          String.replace(output, "6:call", "999:call")
        ] do
      assert_raise RuntimeError, fn -> DialyzerCheck.warnings!(bad, 2, root) end
    end

    assert_raise RuntimeError, fn -> DialyzerCheck.warnings!("", 0, root) end
  end

  test "requires an unambiguous source path", %{root: root} do
    path = Path.join(root, "apps/other/lib/sample.ex")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, @source)

    for header <- ["lib/sample.ex:6:call", "lib/unknown.ex:6:call"] do
      assert_raise RuntimeError, fn -> DialyzerCheck.warnings!(report([header]), 2, root) end
    end

    assert [{@key, _}] = DialyzerCheck.warnings!(report(["#{@source_path}:6:call"]), 2, root)
  end

  defp report(headers) do
    summary = "Total errors: #{length(headers)}, Skipped: 0, Unnecessary Skips: 0"

    body =
      for header <- headers, do: "\e[31m#{header}\e[0m\nmessage\n#{String.duplicate("_", 80)}"

    result = if headers == [], do: "passed successfully", else: "warnings were emitted"
    Enum.join([summary] ++ body ++ ["done (#{result})"], "\n")
  end
end
