#!/bin/sh
set -eu

work=$(mktemp -d /tmp/gsmlg-commander.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
tar -xzf "$1" -C "$work"
cd "$work"

test ! -e bin/gsmlg_commander.bat
export GSMLG_CONFIG_PATH="$work/check.toml"
printf '[commander]\nstart = false\n' > "$GSMLG_CONFIG_PATH"

# A mismatched exec-port can start successfully but fail to decode stdout.
export CHECK='
  {:ok, _} = Application.ensure_all_started(:erlexec)
  {:ok, [stdout: output]} = :exec.run("echo commander-ok", [:sync, :stdout], 5000)
  "commander-ok\n" = IO.iodata_to_binary(output)
  IO.puts("Verified command output from the packaged Commander helper")
'
export SHELL=/bin/sh
if [ "$(id -u)" = 0 ]; then
  # The FreeBSD build VM runs as root. Run the helper as an unprivileged user.
  chown -R nobody "$work"
  su -m nobody -c 'env USER=nobody HOME="$PWD" bin/gsmlg_commander eval "$CHECK"'
else
  bin/gsmlg_commander eval "$CHECK"
fi
