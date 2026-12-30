Code.require_file("lib/dialyzer_check.ex", __DIR__)

alias GSMLG.DialyzerCheck

root = Path.expand("..", __DIR__)

baseline =
  File.read!(Path.join(__DIR__, "dialyzer-baseline.txt")) |> String.split("\n", trim: true)

IO.puts("Running mix dialyzer with the checked-in warning baseline")
{output, status} = System.cmd("mix", ["dialyzer"], cd: root, stderr_to_stdout: true)
IO.write(output)
warnings = DialyzerCheck.warnings!(output, status, root)
{added, removed} = DialyzerCheck.compare(warnings, baseline)

IO.puts(
  "Dialyzer found #{length(warnings)} warnings, #{length(added)} added, #{length(removed)} removed"
)

for key <- removed, do: IO.puts("Resolved, remove from baseline  #{key}")

for {key, location} <- added do
  IO.puts(:stderr, "New warning at #{location}  #{key}")
end

if added != [], do: System.halt(1)
