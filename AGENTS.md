# AGENTS.md

## Build & Development Commands

```bash
# Setup (all apps)
mix setup

# Run dev server (starts both web:4110 and admin:4111)
mix phx.server

# Run all tests
mix test

# Run tests for a specific app
mix test apps/gsmlg/test/
mix test apps/gsmlg_web/test/

# Run a single test file
mix test apps/gsmlg_web/test/gsmlg_web/controllers/blog_controller_test.exs

# Run a single test by line number
mix test apps/gsmlg_web/test/gsmlg_web/controllers/blog_controller_test.exs:42

# Compile with CI-level strictness
mix compile --warnings-as-errors

# Linting
mix format --check-formatted
mix credo --strict
elixir scripts/check_dialyzer.exs

# Database
mix ecto.create && mix ecto.migrate
mix ecto.gen.migration <name> -r GSMLG.Repo

# Install JavaScript workspace dependencies (frozen install: mix npm.ci)
mix npm.install

# Build assets with DuskmoonBundler
mix assets.build
mix assets.deploy

# Build Docker image (local, bypassing nexus mirror)
docker build -f Dockerfile.alpine \
  --build-arg HEX_MIRROR=https://repo.hex.pm \
  --build-arg NPM_CONFIG_REGISTRY=https://registry.npmjs.org \
  -t gsmlg-umbrella .

# Pre-release asset build (both web apps)
mix prerelease

# Production release
MIX_ENV=prod mix release gsmlg_umbrella

# Update version in all mix.exs files
scripts/update_version.sh 1.2.3

# Release operations (production)
./bin/gsmlg_umbrella eval "GSMLG.Release.migrate()"
./bin/gsmlg_umbrella eval "GSMLG.Release.rollback(GSMLG.Repo, 20231001000000)"
./bin/gsmlg_umbrella eval "GSMLG.Release.list_users()"
./bin/gsmlg_umbrella eval 'GSMLG.Release.reset_password("admin@example.com", "new_password")'
```

## Development Environment

Uses [devenv](https://devenv.sh/) (Nix-based). `devenv shell` automatically:
- Starts PostgreSQL with Unix socket (sets `PGHOST`, `DATABASE_URL`)
- Creates `gsmlg_dev` and `gsmlg_test` databases with `gsmlg_dev` user
- Provides Elixir 1.18.6, OTP 28, Rust and Cargo from the stable nixpkgs input

## CI

GitHub Actions runs `mix compile --warnings-as-errors`, `mix format --check-formatted`, `mix credo --strict`, the [Dialyzer regression check](docs/reference/dialyzer.md) and tests on pushes to main/develop and PRs to main. New Dialyzer warnings and incomplete analysis fail CI. CI uses Elixir 1.18.4 + OTP 28, Node.js 26 LTS/npm and PostgreSQL 16. Node selection follows the root `.node-version`. The root `package.json` declares Node.js >= 24.

The project requires Elixir >= 1.18.0 and OTP >= 28.0. Development uses the locked Nix Elixir 1.18.6 package. CI and Docker builders use Elixir 1.18.4, whose regular and Alpine images support both amd64 and arm64.

Releases are triggered manually via the `release` workflow dispatch (inputs: `release-version`, `revision`). It builds the Docker image and Elixir tarballs in parallel, then creates a GitHub release with auto-generated notes.

## Project Architecture

**Elixir umbrella** with apps under `apps/`. The key ones:

| App | Purpose |
|-----|---------|
| `gsmlg` | Core domain: Ecto schemas, Repo, PubSub, supervision tree for all business services |
| `gsmlg_web` | Public Phoenix app (port 4110). LiveView and Hologram |
| `gsmlg_admin_web` | Admin Phoenix app (port 4111). Storage and Gao Knowledge management, Commander control |
| `gsmlg_gao_knowledge` | OKF file library on embedded ESS, derived projections and two file MCP tools |
| `gsmlg_config` | TOML-based config system. Loads config, validates via NimbleOptions, applies to Application env |
| `gsmlg_commander` | Dual-mode command system: agent (outbound WebSocket) or server (session management) |
| `gsmlg_component` | Shared Phoenix UI, DuskMoon/MDEx Markdown and CSS |
| `gsmlg_telemetry` | Structured logging, metrics collection, file/console backends |

Other utility apps: `gsmlg_couchdb`, `gsmlg_web_push`, `gsmlg_tor`, `gsmlg_logger`.

The `gsmlg_mac`, `gsmlg_ip_geo` and `gsmlg_whois` service apps have been removed for extraction to another project. Their public toolbox UI remains, with disabled lookup controls and a temporary-unavailability notice; the existing lookup APIs return HTTP 503.

### Configuration System

Configuration flows through a custom TOML-based system, **not** standard Elixir config files alone:

1. **`config/runtime.exs`** calls `GSMLG.Config.Loader.load/1` which reads TOML files in priority order:
   - `GSMLG_CONFIG_PATH` env var (production: `/etc/gsmlg_umbrella.toml`)
   - `apps/gsmlg_config/priv/gsmlg.{env}.toml`
   - `apps/gsmlg_config/priv/gsmlg.toml` (fallback)
2. **`GSMLG.Config.Schema`** validates sections using NimbleOptions
3. **`GSMLG.Config.Setup`** applies validated config to Application env (Ecto Repo, Phoenix Endpoints, etc.)
4. **`GSMLG.Application.start/2`** also calls `GSMLG.Config.config() |> GSMLG.Config.Setup.setup()` synchronously before starting the supervision tree

When adding new config fields: update the TOML file, add to schema.ex, add to setup.ex, and update the default in `gsmlg.toml`.

### Supervision Tree

`GSMLG.Application` (core app) starts sequentially:
`SimpleCache → SessionProcess.Supervisor → TaskSupervisor → Repo → PubSub → CommandPlatform.Supervisor → WebPush.Subscriptions → Node.Supervisor → Chess.Supervisor`

`GSMLG.Web.Application`: `Telemetry → Endpoint`
`GSMLG.AdminWeb.Application`: `Telemetry → Endpoint → Guardian.DB.Sweeper`

### Authentication

Guardian (JWT) for both web apps, with DB-backed token persistence via `GuardianDB`:
- **`GSMLG.Web.Guardian`** — public web app auth
- **`GSMLG.AdminWeb.Guardian`** — admin app auth (includes `Guardian.DB.Sweeper` for token cleanup)

Auth methods: username/password (`GSMLG.Accounts.Auth`) and magic link email authentication for public web. The unfinished GitHub sign-in integration and Ueberauth dependencies are removed; API-provider OAuth credentials use the independent `GSMLG.ApiProvider.OAuth` implementation.

Router pipelines: `maybe_browser_auth` / `maybe_api_auth` (optional auth), `ensure_authed_access` (required auth). Admin routes also use `ensure_session_process_started` for `phoenix_session_process` integration.

### Storage

`gsmlg_storage` uses the standalone `ExStorageServiceSdk` for S3-compatible file and manifest operations. The admin storage browser inventories S3 directly. `GSMLG.Storage.ByteRange` supplies shared HTTP range parsing. Storage credentials and custom S3 endpoints remain supported.


### Gao Knowledge

`gsmlg_gao_knowledge` owns the OKF file library. ESS/S3 stores authoritative bytes, paths and portable metadata. PostgreSQL stores derived projections, durable edits and scan/index progress. Explicit dedicated-bucket policy enforces a portable file/directory namespace at the ESS commit boundary. Supporting directories remove only the terminal `.md`, including reserved `index.md` and `log.md` files.

The admin UI at `/gao_knowledge` provides document creation, editing, text search and ordinary uploads. Admin Guardian bearer authentication protects `/mcp/gao_knowledge`, whose tools are exactly `knowledge.read` and `knowledge.edit`. Optional external index settings live in `[gao_knowledge]`. `devenv up` prepares the local `library` bundle using a persistent development ESS key and root under `.devenv/state/gao-knowledge/`.

GaoNote and sync v1 are retired. Ordinary retirement migration `20261203000000` removes empty retired tables and preserves populated sources while marking the required migration applied. Verified later data deletion uses explicit manual path `gsmlg/priv/repo/manual_migrations`, version `20261203000100`, and one-time `GSMLG_RETIRE_GAO_NOTE_DATA=1`. A shared helper under `priv/repo` owns the exact table/storage/job predicates. Keep historical migrations executable for upgrades. Current operator commands cover namespace policy, scans, rebuilds and portable import/export. See `docs/gao_knowledge/operator-runbook.md` for preserved-source operation and the irreversible purge boundary.

### Database

PostgreSQL in production and CI. Dev supports both TCP (`POSTGRES_HOST`) and Unix socket (`PGHOST` env var set by devenv/nix). Ecto repo is `GSMLG.Repo` in the `gsmlg` app.

### Frontend

Phoenix LiveView and Hologram render pages; shared Markdown is rendered on the server by DuskMoon/MDEx. Shared UI and CSS live in `apps/gsmlg_component/`. Both web apps use DuskmoonBundler 10.1 for JavaScript, Tailwind CSS v4, manifests and development HMR. Named profiles are `gsmlg_web` and `gsmlg_admin_web`. Serve source JS under `/assets/js/`, generated CSS under `/assets/css/`, and static service workers at `/sw.js`.

The public `gsmlg_web` app uses native HTML/HEEx and DuskMoon CSS, with Phoenix or plain JavaScript interactions. Do not render custom elements or register custom-element packages there, including through shared layouts and component wrappers. Choose native-rendering `duskmoon_phoenix` components; use `type="submit"` only for wired form submission and native `type="button"` for non-submit actions. The admin app has its own component requirements.

### UI Framework: Duskmoon

This project uses the DuskMoon UI system for all UI.

## UI Library

This project uses the DuskMoon UI system:

- **`duskmoon_phoenix`** — Phoenix LiveView UI component library (primary web UI, Duskmoon Web 2.9)
- **`duskmoon_icons`** — Use original DuskMoon icons through `<.dm_icon name="ui:search" />` and project marks through `<.dm_icon name="brand:gsmlg-umbrella" />`. Request missing icons in [DuskMoon Design](https://github.com/duskmoon-dev/design/issues) with the `internal request` label. Do not use third-party icons.
- **`@duskmoon-dev/core`** — Core Tailwind CSS plugin and utilities
- **`@duskmoon-dev/elements`** — Base web components
- **`@duskmoon-dev/art-elements`** — Art/decorative web components

Do NOT use DaisyUI or other CSS component libraries. Do NOT use `core_components.ex` — use `duskmoon_phoenix` components instead.
Use `@duskmoon-dev/core/plugin` as the Tailwind CSS plugin.

### Reporting issues or feature requests

If you encounter missing features, bugs, or need functionality not yet available in any DuskMoon package, open a GitHub issue in the appropriate repository with the label `internal request`:

- **`duskmoon_phoenix`** — https://github.com/duskmoon-dev/duskmoon-web/issues
- **`@duskmoon-dev/core`** — https://github.com/duskmoon-dev/duskmoon-web/issues
- **`@duskmoon-dev/css-art`** — https://github.com/duskmoon-dev/duskmoon-web/issues
- **`@duskmoon-dev/elements`** — https://github.com/duskmoon-dev/duskmoon-web/issues
- **`@duskmoon-dev/art-elements`** — https://github.com/duskmoon-dev/duskmoon-web/issues

## Critical Gotchas

### Erlang Kernel Logger
- `config :kernel, :logger` in Elixir config files causes a build/boot crash: "Cannot configure base applications: [:kernel]"
- The default Erlang handler is removed in `rel/vm.args.eex` with `-kernel logger [{handler,default,undefined}]`
- Early boot `=INFO REPORT====` messages can still appear via the legacy error_logger path — this is expected

### Docker / Deployment
- Production server: `tkgsmlg`, Docker Compose at `/root/dc/docker-compose.yaml`
- Image: `ghcr.io/gsmlg-dev/gsmlg-umbrella:latest`
- The Nexus mirror (`nexus.gsmlg.net`) frequently times out — use official Hex/npm registries for local builds
- `GSMLG_CONFIG_PATH` must be set in docker-compose to point to the TOML config file
- `Dockerfile` base image (`ghcr.io/gsmlg-dev/phoenix`) must be pinned to a specific version tag (e.g. `1.8.5`), not `:latest` — GHCR CDN inconsistency after a rebuild causes the `latest` manifest SHA to resolve but its content to 404

### JS Package Management
- Use `mix npm.install` from the umbrella root (`duskmoon_npm`); commit the root `package-lock.json`. CI and Docker use `mix npm.ci` for frozen installs. `node_modules/` and the unused legacy `bun.lock` remain ignored.
- List directly imported packages in the owning app's `package.json`. Use `.jsx` for files containing JSX.
- Vize uses its supported Rust source build via `config :rustler_precompiled, :force_build, duskmoon_vize: true`. The GNU prebuilts require glibc 2.43, which is newer than the Debian builder's glibc.
- Native dependency builds require Rust 1.99.0 or later. `rust-toolchain.toml` pins the Rustup toolchain used by CI and matches the Docker builder stages.
- DuskmoonBundler and `duskmoon_npm` install dependencies and build assets through Mix without Node.js or the npm CLI. To run the JavaScript tests with `npm test`, provide Node.js 26 LTS and npm separately (minimum Node.js 24). No React SSR process or separate JavaScript runtime ships in releases. Legacy TOML `bun_path` and `tailwind_path` are accepted and ignored.

### Telemetry File Backend
- The file backend JSON-encodes all telemetry events. Phoenix events include `%Plug.Conn{}` in metadata, which has no `Jason.Encoder` implementation.
- `sanitize_for_json/1` in `file.ex` handles this by converting non-encodable terms (structs, PIDs, functions) to inspected strings before encoding.
- Use `GSMLG.Telemetry.info/2`, `error/2`, `span/3` instead of `Logger` directly for structured JSON logging in production.

## Active Technologies
- Elixir 1.18 / OTP 28 (001-blog-multilang)
- PostgreSQL via `GSMLG.Repo`. Two schema changes: new `source_locale` column on `blogs`; new `blog_translations` table. (001-blog-multilang)
- Elixir 1.18 / OTP 28 + Ecto, Styx 0.1, Tesla + http_fetch (HTTP), Phoenix.PubSub, duskmoon_phoenix, Mox (test) (001-blog-multilang)
- PostgreSQL (Ecto). Styx uses same Repo. No Mnesia or CouchDB required for this feature. (001-blog-multilang)

## Recent Changes
- 001-blog-multilang: Added Elixir 1.18 / OTP 28
