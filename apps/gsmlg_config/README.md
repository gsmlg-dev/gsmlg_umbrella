# GSMLG.Config

Layered TOML configuration system for GSMLG applications with support for environment-specific configs, environment variable overrides, and custom config file paths.

## TOML dependency

TOML parsing is provided by the umbrella application
[`apps/gsmlg_toml`](../gsmlg_toml), declared as
`{:gsmlg_toml, in_umbrella: true}`. Its parser source and regression suite are
maintained separately from this application's GSMLG-specific loader, schema,
transforms and setup. The parser uses the shared umbrella build, dependency,
configuration and root lockfile paths.

External applications that only need TOML parsing can use the independently
Hex-buildable `gsmlg_toml` package with `{:gsmlg_toml, "~> 5.13.10"}`. It has no
runtime dependencies. For scoped parser tests, run
`cd apps/gsmlg_toml && mix test --no-start` from the repository root.

## Features

- **TOML-based configuration** - Human-readable configuration format
- **Environment-specific configs** - Separate configs for dev, test, and prod
- **Environment variable overrides** - Override any config via `GSMLG_*` env vars
- **Custom config paths** - Specify config file via environment variable or command line
- **Deep merging** - Configuration layers are intelligently merged
- **Schema validation** - Ensures configuration correctness

## Configuration Path Priority

The configuration file is loaded from the first available source:

1. **Command line argument** (production releases only):
   ```bash
   ./bin/gsmlg_umbrella start --config=/etc/gsmlg/production.toml
   ```

2. **Environment variable**:
   ```bash
   export GSMLG_CONFIG_PATH=/etc/gsmlg/production.toml
   mix phx.server
   ```

3. **Programmatic option**:
   ```elixir
   GSMLG.Config.Loader.load(config_path: "/custom/config.toml")
   ```

4. **Default paths** (in order):
   - `apps/gsmlg_config/priv/gsmlg.{env}.toml` (e.g., `gsmlg.dev.toml`)
   - `apps/gsmlg_config/priv/gsmlg.toml` (fallback)

## Usage Examples

### Development (with Mix)

```bash
# Use default config for current environment
mix phx.server

# Use custom config file
GSMLG_CONFIG_PATH=/path/to/custom.toml mix phx.server
```

### Production (Release)

```bash
# Use default config
./bin/gsmlg_umbrella start

# Use custom config via command line
./bin/gsmlg_umbrella start --config=/etc/gsmlg/production.toml

# Use custom config via environment variable
GSMLG_CONFIG_PATH=/etc/gsmlg/production.toml ./bin/gsmlg_umbrella start
```

### Environment Variable Overrides

Override any configuration value using `GSMLG_*` environment variables with double underscores for nesting:

```bash
# Override database hostname
export GSMLG_DATABASE__HOSTNAME=db.production.com

# Override web port
export GSMLG_WEB__PORT=8080

# Start application with overrides
mix phx.server
```

## Configuration File Format

Configuration files use TOML format:

```toml
# gsmlg.toml

[database]
username = "gsmlg_user"
hostname = "localhost"
port = 3306

[web]
port = 4110
host = "localhost"

[admin_web]
port = 4111
```

## Gao Knowledge

Configure the independent file library in TOML.

```toml
[gao_knowledge]
enabled = true
namespace_policy = "dedicated-bucket"
data_root = "/var/lib/gao-knowledge"
listener_ip = "127.0.0.1"
listener_port = 9030
semantic_index = false
index_url = ""
search_url = ""
search_token = ""
minimum_score = 0.01

[[gao_knowledge.bundles]]
id = "team"
bucket = "gao-knowledge-team"
prefix = "docs/"
```

Supply `ESS_MASTER_KEY` through the service secret environment and preserve its value with the persistent ESS root. Each bundle uses its exact bucket/prefix mapping. The optional external index reads its service URLs and token from this same section. Generic environment overrides use names such as `GSMLG_GAO_KNOWLEDGE__DATA_ROOT`.

`devenv up` prepares the development `library` bundle and a private persistent key under `.devenv/state/gao-knowledge/`. Production startup, namespace activation and the GaoNote retirement boundary are documented in the operator runbook. [Gao Knowledge operator runbook](../../docs/gao_knowledge/operator-runbook.md)

## Programmatic Usage

```elixir
# Load configuration
{:ok, config} = GSMLG.Config.Loader.load(env: :prod)

# Load with custom path
{:ok, config} = GSMLG.Config.Loader.load(
  config_path: "/etc/gsmlg/custom.toml",
  validate: true
)

# Load and raise on error
config = GSMLG.Config.Loader.load!(env: :prod)
```

## Installation

Add `gsmlg_config` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:gsmlg_config, "~> 5.13.10"}
  ]
end
```

