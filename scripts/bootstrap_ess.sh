#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
source_dir="$root/.ess-source"
repository=https://github.com/gsmlg-opt/ex_storage_service.git
revision=$(cat "$root/ess-source.lock")

if [[ ! "$revision" =~ ^[0-9a-f]{40}$ ]]; then
  echo "Invalid ESS source revision in ess-source.lock." >&2
  exit 1
fi

verify() {
  local checkout=$1

  if [[ -L "$checkout" || ! -d "$checkout/.git" ]] ||
    [[ $(git -C "$checkout" config --get remote.origin.url) != "$repository" ]] ||
    [[ $(git -C "$checkout" rev-parse HEAD) != "$revision" ]] ||
    [[ -n $(git -C "$checkout" status --porcelain --untracked-files=all) ]] ||
    [[ ! -f "$checkout/apps/ex_storage_service/mix.exs" ]] ||
    [[ ! -f "$checkout/apps/ex_storage_service_s3/mix.exs" ]]; then
    echo "ESS source at $checkout must be a clean checkout of $revision from $repository." >&2
    return 1
  fi
}

if [[ -e "$source_dir" || -L "$source_dir" ]]; then
  verify "$source_dir"
else
  staging="$root/.ess-source.bootstrap"
  if ! mkdir -- "$staging"; then
    echo "ESS bootstrap staging directory already exists at $staging." >&2
    exit 1
  fi
  trap 'rm -rf -- "$staging"' EXIT

  if [[ -e "$source_dir" || -L "$source_dir" ]]; then
    verify "$source_dir"
    exit
  fi

  git init --quiet "$staging"
  git -C "$staging" remote add origin "$repository"
  git -C "$staging" -c protocol.version=2 fetch --depth=1 --filter=blob:none origin "$revision"
  git -C "$staging" sparse-checkout set apps/ex_storage_service apps/ex_storage_service_s3
  git -C "$staging" checkout --quiet --detach "$revision"
  verify "$staging"
  mv -- "$staging" "$source_dir"
  trap - EXIT
fi
