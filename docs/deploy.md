# Deployment Guide

This guide covers deployment for the umbrella service and Commander workers:

| Release | Purpose | Artifact |
| --- | --- | --- |
| `gsmlg_umbrella` | Main service: public web, admin web, database-backed domain services, Scout server, Commander platform | `gsmlg.tar.gz` or Docker image |
| `gsmlg_commander` | Remote Commander worker that connects back to the admin platform over WebSocket | `commander-<os>-<arch>.tar.gz` |

The GitHub `release` workflow builds the umbrella and Commander tarballs and the umbrella Docker image. Nix flakes expose both packages.

## Prerequisites

Production hosts need:

- PostgreSQL reachable by the umbrella app.
- `openssl` and system CA certificates for release hosts.

Generate production secrets before deploying. Do not reuse checked-in development secrets.

```bash
mix phx.gen.secret
```

## Build And Release Artifacts

### GitHub Release Workflow

Dispatch `.github/workflows/release.yml` with a semantic version and a revision:

```bash
gh workflow run release.yml \
  -f release-version=5.6.0 \
  -f revision=$(git rev-parse HEAD)
```

The workflow publishes:

- `gsmlg.tar.gz`
- `commander-linux-amd64.tar.gz`
- `commander-linux-arm64.tar.gz`
- `commander-macos-amd64.tar.gz`
- `commander-macos-arm64.tar.gz`
- `commander-freebsd-amd64.tar.gz`
- `ghcr.io/gsmlg-dev/gsmlg-umbrella:v<version>`
- `ghcr.io/gsmlg-dev/gsmlg-umbrella:latest`

The root Mix version, every `apps/*/mix.exs`, and the project versions in
`package.json` and `package-lock.json` must match. Dependency versions are not changed. For
local changes, use `scripts/update_version.sh <version>` and check with
`scripts/update_version.sh --check`. The updater discovers new applications
automatically; CI runs the check without starting services.

The release workflow stamps the input version and creates an annotated
`v<version>` tag pointing to the versioned source commit. All Docker, Elixir,
and Commander jobs check out that immutable commit. The version commit is
published through the release tag; preparation does not push a development
branch. Tags are never overwritten. A failed build can leave a prepared tag;
retry with the same source tree and version, or use that tag as `revision`.

Hex publication for all applications under `apps/` is suspended. Release jobs
build Docker images and application tarballs without building or publishing Hex
packages, and do not require `HEX_API_KEY`. Internal application dependencies
resolve directly through `in_umbrella: true`, without release-version constraints.
The packaging implementation and app metadata remain available for future
restoration, but `scripts/hex_packages.exs build` and `publish` exit with an
explicit error.
Restoring publication will require reviewing standalone dependency requirements
before re-enabling the release jobs. Existing Docker/GHCR credentials remain
required.

Product release versions must also form a valid Docker tag (`v<version>` is at
most 128 characters). Prereleases such as `2.0.0-rc.1` are supported; SemVer
build metadata containing `+` is rejected before preparing a release tag.

Download release tarballs from:

```text
https://github.com/gsmlg-dev/gsmlg_umbrella/releases/download/v<VERSION>/<ARTIFACT>
```

### Local Mix Releases

Build the Commander terminal helper from the locked `erlexec` source. Its
default downloader can select a newer helper with an incompatible output
format. If you have already compiled the dependency, run
`MIX_ENV=prod REBUILD_ERLEXEC=1 mix deps.compile erlexec --force` first.

```bash
export REBUILD_ERLEXEC=1
bash scripts/bootstrap_ess.sh
MIX_ENV=prod mix deps.get
MIX_ENV=prod mix compile
MIX_ENV=prod mix prerelease
MIX_ENV=prod mix release gsmlg_umbrella --overwrite
MIX_ENV=prod mix release gsmlg_commander --overwrite
```

Local release outputs are created under `_build/prod/rel/<release_name>`.
Run `sh scripts/test/commander_release.sh _build/prod/gsmlg_commander-<version>.tar.gz`
to check that the packaged helper can return command output. This check runs
on each release platform before uploading the archive.

### Nix Packages

```bash
nix build .#gsmlg-umbrella
nix build .#gsmlg-commander
```

The default flake package is `gsmlg-umbrella`.

## Shared Runtime Configuration

All releases load TOML configuration through `GSMLG_CONFIG_PATH`.

```bash
export GSMLG_CONFIG_PATH=/etc/gsmlg_umbrella.toml
```

If `GSMLG_CONFIG_PATH` is unset, the `gsmlg_commander` release uses
`$HOME/.config/gsmlg/commander/config.toml` by default and creates that file when
it does not exist. Other releases fall back to the embedded files from
`apps/gsmlg_config/priv/`.

Use separate config files per host when the roles differ:

- `/etc/gsmlg_umbrella.toml` for the main service.
- `$HOME/.config/gsmlg/commander/config.toml` for Commander workers.

### Main Service Config

When upgrading from releases with proxy rule subscriptions, remove the obsolete
`[proxy_rules]` section from your TOML. Keep the two local lists for import
into [Yellow Dog Management](https://github.com/gsmlg-dev/yellow-dog).
This release no longer serves those downloads or redirects their URLs.

Minimal shape for the umbrella service:

```toml
[database]
username = "gsmlg"
password = "CHANGE_ME"
hostname = "postgres.example.internal"
port = 5432
database = "gsmlg_prod"
pool_size = 10
show_sensitive_data_on_connection_error = false

[web]
url = "https://gsmlg.example.com"
secret_key_base = "CHANGE_ME"
port = 4110
server = true
user_register = false
enable_adsense = false
show_icp = false

[admin_web]
url = "https://admin.gsmlg.example.com"
secret_key_base = "CHANGE_ME"
port = 4111
server = true
user_register = false

[commander]
start = false
name = "platform"
platform_url = "wss://admin.gsmlg.example.com/commander-socket/websocket"
platform_key = "CHANGE_ME_SHARED_COMMANDER_KEY"
```

The umbrella app starts the public endpoint, admin endpoint, Scout server, and supporting domain services. It also provides the admin-side Commander and Scout dashboards. Scout remote fetching is unavailable until the Commander integration is ready. The fetch submission endpoints return HTTP 503.

### Commander Worker Config

Commander workers connect outbound to the admin platform:

```toml
[commander]
start = true
server = false
name = "commander-edge-01"
umbrella_server_url = "https://admin.gsmlg.example.com"
platform_key = "CHANGE_ME_SHARED_COMMANDER_KEY"
features = ["pty"]
```

`platform_key` must match the key configured for the admin platform. The worker does not need inbound ports opened.

## Deploy The Umbrella App

### Tarball Release

```bash
VERSION=5.6.0
if ! getent group gsmlg >/dev/null; then
  sudo groupadd --system gsmlg
fi
if ! id -u gsmlg >/dev/null 2>&1; then
  sudo useradd --system --gid gsmlg --home-dir /opt/gsmlg \
    --shell /usr/sbin/nologin gsmlg
fi
sudo mkdir -p /opt/gsmlg
sudo install -d -o gsmlg -g gsmlg -m 0750 /var/lib/mnesia /var/log/gsmlg
sudo install -d -o root -g gsmlg -m 0750 /etc/gsmlg
# Stop the service before provisioning or migration.
if systemctl is-active --quiet gsmlg-umbrella.service; then
  sudo systemctl stop gsmlg-umbrella.service
fi

curl -L -o /tmp/gsmlg.tar.gz \
  "https://github.com/gsmlg-dev/gsmlg_umbrella/releases/download/v${VERSION}/gsmlg.tar.gz"
sudo tar -xzf /tmp/gsmlg.tar.gz -C /opt/gsmlg
sudo install -o root -g gsmlg -m 0640 /path/to/gsmlg_umbrella.toml /etc/gsmlg/gsmlg_umbrella.toml
```

Run migrations before starting a new version:

```bash
sudo --user=gsmlg --group=gsmlg -- \
  env GSMLG_CONFIG_PATH=/etc/gsmlg/gsmlg_umbrella.toml \
  /opt/gsmlg/gsmlg/bin/gsmlg_umbrella migrate
```

Start the service:

```bash
sudo --user=gsmlg --group=gsmlg -- \
  env GSMLG_CONFIG_PATH=/etc/gsmlg/gsmlg_umbrella.toml \
  MNESIA_DIR=/var/lib/mnesia \
  /opt/gsmlg/gsmlg/bin/gsmlg_umbrella start
```

### Docker Image

The current Docker images do not set `USER`, so the release runs as root in the
container by default. The `gsmlg` ownership above applies to the tarball service.

```bash
VERSION=5.6.0
docker pull "ghcr.io/gsmlg-dev/gsmlg-umbrella:v${VERSION}"

docker run -d \
  --name gsmlg_umbrella \
  --restart unless-stopped \
  -p 4110:4110 \
  -p 4111:4111 \
  -v /etc/gsmlg/gsmlg_umbrella.toml:/etc/gsmlg_umbrella.toml:ro \
  -v gsmlg-mnesia:/var/lib/mnesia \
  -e GSMLG_CONFIG_PATH=/etc/gsmlg_umbrella.toml \
  -e MNESIA_DIR=/var/lib/mnesia \
  "ghcr.io/gsmlg-dev/gsmlg-umbrella:v${VERSION}"
```

Run migrations with the same image and config:

```bash
docker run --rm \
  -v /etc/gsmlg/gsmlg_umbrella.toml:/etc/gsmlg_umbrella.toml:ro \
  -e GSMLG_CONFIG_PATH=/etc/gsmlg_umbrella.toml \
  "ghcr.io/gsmlg-dev/gsmlg-umbrella:v${VERSION}" \
  /app/bin/gsmlg_umbrella migrate
```

## Deploy Commander

```bash
VERSION=5.6.0
TARGET=linux-amd64
sudo mkdir -p /opt/gsmlg
curl -L -o "/tmp/commander-${TARGET}.tar.gz" \
  "https://github.com/gsmlg-dev/gsmlg_umbrella/releases/download/v${VERSION}/commander-${TARGET}.tar.gz"
sudo tar -xzf "/tmp/commander-${TARGET}.tar.gz" -C /opt/gsmlg
sudo install -d -o gsmlg -g gsmlg -m 0700 /opt/gsmlg/.config/gsmlg/commander
sudo install -o gsmlg -g gsmlg -m 0600 /path/to/config.toml \
  /opt/gsmlg/.config/gsmlg/commander/config.toml

sudo --set-home --user=gsmlg --group=gsmlg -- \
  /opt/gsmlg/commander/bin/gsmlg_commander start
```

Expected result:

- The worker opens an outbound WebSocket derived from `umbrella_server_url`.
- The admin UI can show the Commander under `/commander`.
- No inbound firewall rule is required for the Commander worker.

## systemd Units

Use separate units per role. Adjust paths and users for the target host.

### Umbrella

```ini
[Unit]
Description=GSMLG Umbrella
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
User=gsmlg
WorkingDirectory=/opt/gsmlg/gsmlg
Environment=GSMLG_CONFIG_PATH=/etc/gsmlg/gsmlg_umbrella.toml
Environment=MNESIA_DIR=/var/lib/mnesia
ExecStart=/opt/gsmlg/gsmlg/bin/gsmlg_umbrella start
ExecStop=/opt/gsmlg/gsmlg/bin/gsmlg_umbrella stop
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
```

### Commander

```ini
[Unit]
Description=GSMLG Commander
After=network-online.target
Wants=network-online.target

[Service]
User=gsmlg
WorkingDirectory=/opt/gsmlg/commander
ExecStart=/opt/gsmlg/commander/bin/gsmlg_commander start
ExecStop=/opt/gsmlg/commander/bin/gsmlg_commander stop
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
```

Enable and start a unit:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now gsmlg-umbrella.service
sudo systemctl status gsmlg-umbrella.service
```

## Post-Deploy Checks

Umbrella:

```bash
curl -fsS http://127.0.0.1:4110/
curl -fsS http://127.0.0.1:4111/
```

Commander:

```bash
journalctl -u gsmlg-commander.service -f
```

Check the admin UI under `/commander`.

## Rollback

Keep the previous release directory or tarball on each host. To roll back:

1. Stop the affected systemd unit.
2. Restore the previous release directory or retarget the symlink used by the unit.
3. Restart the unit.
4. If a database migration must be reverted, use the release rollback helper with the target migration version:

```bash
/opt/gsmlg/gsmlg/bin/gsmlg_umbrella eval \
  "GSMLG.Release.rollback(GSMLG.Repo, 20231001000000)"
```
