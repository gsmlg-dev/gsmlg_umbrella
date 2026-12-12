#!/usr/bin/env bash
set -euo pipefail

repository_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd -- "$repository_root"

if [[ "${MIX_ENV:-dev}" != dev ]]; then
  echo "The local development server requires MIX_ENV=dev." >&2
  exit 1
fi

export MIX_ENV=dev
export GSMLG_CONFIG_PATH="${GSMLG_CONFIG_PATH:-$repository_root/apps/gsmlg_config/priv/gsmlg.dev.toml}"

bash scripts/bootstrap_ess.sh
proxy_rules_state=.devenv/state/proxy-rules
mkdir -p -- "$proxy_rules_state/sources/proxy" "$proxy_rules_state/sources/direct"
GSMLG_GAO_KNOWLEDGE__ENABLED=false mix ecto.create --quiet
GSMLG_GAO_KNOWLEDGE__ENABLED=false mix ecto.migrate

knowledge_state="${DEVENV_STATE:-$repository_root/.devenv/state}/gao-knowledge"
umask 077
mkdir -p -- "$knowledge_state"
knowledge_state=$(cd -- "$knowledge_state" && pwd -P)
identity_file="$knowledge_state/node-name"

if [[ -f "$identity_file" ]]; then
  node_identity=$(<"$identity_file")
  if [[ -n "${GSMLG_DEV_NODE_IDENTITY:-}" && "$GSMLG_DEV_NODE_IDENTITY" != "$node_identity" ]]; then
    echo "The requested node identity does not match the persistent local store." >&2
    exit 1
  fi
else
  if [[ -d "$knowledge_state/metadata" ]]; then
    echo "The existing local store requires its original identity in $identity_file." >&2
    exit 1
  fi
  node_identity="${GSMLG_DEV_NODE_IDENTITY:-gsmlg@${POD_IP:-${HOSTNAME:-127.0.0.1}}}"
  (set -o noclobber; printf '%s\n' "$node_identity" > "$identity_file")
fi

if [[ "$node_identity" != nonode@nohost && ! "$node_identity" =~ ^gsmlg@[^[:space:]@]+$ ]]; then
  echo "The persisted local node identity is invalid." >&2
  exit 1
fi

ESS_MASTER_KEY=$(elixir scripts/dev/ess_key.exs "$knowledge_state/master.key")
export ESS_MASTER_KEY
export GSMLG_GAO_KNOWLEDGE__DATA_ROOT="$knowledge_state"
export GSMLG_GAO_KNOWLEDGE__ENABLED=true
export HOLOGRAM_START=1

if [[ "$node_identity" == nonode@nohost ]]; then
  export GSMLG_DEV_NODE_MODE=standalone
  exec mix run --no-start scripts/dev/server.exs
else
  export GSMLG_DEV_NODE_MODE=named
  exec elixir --name "$node_identity" -S mix run --no-start scripts/dev/server.exs
fi
