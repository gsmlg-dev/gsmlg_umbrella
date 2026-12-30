# Dialyzer regression check

Run `elixir scripts/check_dialyzer.exs` at the umbrella root after installing
dependencies. The script runs `mix dialyzer`, prints its full report, then
lists any new and resolved warnings. Run `elixir scripts/test/dialyzer_check_test.exs`
to test the comparison without building a PLT.

The initial [baseline](../../scripts/dialyzer-baseline.txt) comes from the
[101 warnings on 956480f](https://github.com/gsmlg-dev/gsmlg_umbrella/actions/runs/52575385898/job/162678080296).
Each line allows one occurrence of a warning kind in a particular app, file,
module and declaration. The checker uses source locations to identify functions
by name and arity, types and specs. Generated code reported at module scope
uses `<module>`. Line shifts are harmless. Two warnings of the same kind in
the same declaration are distinguishable only by their count.

Fix new warnings before merging. When a fix removes a warning, delete one
matching line for each resolved occurrence so it cannot silently return.
Review path or declaration renames against the old diagnostic before moving
an entry. The checker never updates the baseline itself.

The checker expects the default Dialyxir output from the locked dependency.
It accepts exit code 0 with a clean report and 2 with fully accounted warnings.
It fails on new warnings, other exit codes, skipped diagnostics, incomplete
reports or ambiguous source paths. Recheck the parser against a real report
when upgrading Dialyxir.
