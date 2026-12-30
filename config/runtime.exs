import Config

# Releases do not carry MIX_ENV; Hologram needs the runtime environment explicitly.
System.put_env("HOLOGRAM_ENV", Atom.to_string(config_env()))

# Load GSMLG configuration from TOML files
# This happens before any applications start, ensuring configuration is available
# Configuration sources (in precedence order):
#   1. GSMLG_CONFIG_PATH environment variable - Custom config file path
#   2. apps/gsmlg_config/priv/gsmlg.{env}.toml - Environment-specific config
#   3. apps/gsmlg_config/priv/gsmlg.toml - Fallback default config
#   4. GSMLG_* environment variables - Runtime overrides
#
# Example: GSMLG_CONFIG_PATH=/custom/config.toml mix phx.server

# Resolve config directory - works in both Mix and release environments
config_dir =
  case :code.priv_dir(:gsmlg_config) do
    {:error, _} ->
      # Fallback for Mix environment
      Path.expand("../apps/gsmlg_config/priv", __DIR__)

    priv_dir ->
      List.to_string(priv_dir)
  end

env_config_file = Path.join(config_dir, "gsmlg.#{config_env()}.toml")
fallback_config_file = Path.join(config_dir, "gsmlg.toml")

# Check if at least one config file exists
has_config? =
  System.get_env("GSMLG_CONFIG_PATH") != nil or
    File.exists?(env_config_file) or
    File.exists?(fallback_config_file)

# Skip GSMLG.Config loading entirely when SKIP_SANDBOX_POOL is set (for CI migrations)
# This avoids any interference with the database pool configuration
skip_config_loading? = System.get_env("SKIP_SANDBOX_POOL") != nil

if Code.ensure_loaded?(GSMLG.Config.Loader) and has_config? and not skip_config_loading? do
  fail_closed? =
    GSMLG.Config.Loader.fail_closed_on_error?(env: config_env(), config_dir: config_dir)

  try do
    case GSMLG.Config.Loader.load(env: config_env(), config_dir: config_dir) do
      {:ok, gsmlg_config} ->
        # Store the loaded configuration for the application to access
        config :gsmlg_config, :loaded_config, gsmlg_config

        config :gsmlg_config,
               :loaded_config_path,
               Application.fetch_env!(:gsmlg_config, :loaded_config_path)

        if caddy_config = gsmlg_config[:caddy] do
          caddy_mode =
            case caddy_config[:mode] do
              "embedded" -> :embedded
              "external" -> :external
              mode when mode in [:embedded, :external] -> mode
              _ -> :external
            end

          config :caddy,
            start: caddy_config[:start] == true,
            mode: caddy_mode,
            admin_url: caddy_config[:admin_url],
            health_interval: caddy_config[:health_interval]
        end

        # Apply configuration via Setup module
        if Code.ensure_loaded?(GSMLG.Config.Setup) do
          GSMLG.Config.Setup.setup(gsmlg_config)
        end

        case gsmlg_config[:gao_knowledge] do
          %{enabled: true, data_root: root} = knowledge ->
            metadata = Path.join(root, "metadata")
            master_key = System.get_env("ESS_MASTER_KEY") || ""

            case Base.decode64(master_key) do
              {:ok, <<_::256>>} -> :ok
              _ -> raise "ESS_MASTER_KEY must contain a base64-encoded 32-byte key"
            end

            config :gsmlg_gao_knowledge, :settings, knowledge

            config :concord,
              cluster_enabled: true,
              clustering: false,
              data_dir: metadata,
              vsr: [
                group_id: :ex_storage_service_metadata,
                replica_id: node(),
                members: [%{id: node(), endpoint: node()}],
                storage: :file,
                bootstrap: false
              ]

            config :ex_storage_service,
              data_root: root,
              blob_root: Path.join(root, "cas"),
              tmp_root: Path.join(root, "cas/tmp"),
              ra_root: Path.join(root, "ra"),
              metadata_root: metadata,
              instance_config: [auto_start: false, web_enabled: false],
              master_key: master_key,
              s3_auth_enabled: true

            config :ex_storage_service_s3, enabled: false

          _ ->
            :ok
        end

      {:error, reason} ->
        if fail_closed? do
          raise "invalid configuration for an enabled Browser, Commander or Gao Knowledge component"
        else
          IO.warn("Failed to load GSMLG configuration: #{inspect(reason)}")
          IO.warn("Using default configuration")
        end
    end
  rescue
    e ->
      if fail_closed? do
        reraise e, __STACKTRACE__
      else
        IO.warn("Error loading GSMLG configuration: #{inspect(e)}")
        IO.warn("Using default configuration")
      end
  end
else
  if Code.ensure_loaded?(GSMLG.Config.Loader) and not skip_config_loading? do
    IO.warn("No GSMLG configuration file found in #{config_dir}")
    IO.warn("Looked for: gsmlg.#{config_env()}.toml or gsmlg.toml")
    IO.warn("Using default configuration")
  end
end

if key = System.get_env("GSMLG_API_PROVIDER_KEY") do
  config :gsmlg, :api_provider_encryption_key, key
end

# Local staging is node-specific and must be configured before storage starts.
for {env, key} <- [
      {"GSMLG_UPLOAD_DISK_BYTES", :upload_disk_bytes},
      {"GSMLG_UPLOAD_DISK_MIN_FREE_BYTES", :upload_disk_min_free_bytes}
    ],
    value = System.get_env(env) do
  case Integer.parse(value) do
    {bytes, ""} when bytes >= 0 -> config :gsmlg_storage, [{key, bytes}]
    _ -> raise "#{env} must be a nonnegative byte count"
  end
end

if dir = System.get_env("GSMLG_UPLOAD_RESERVATION_DIR") do
  if Path.type(dir) != :absolute, do: raise("GSMLG_UPLOAD_RESERVATION_DIR must be absolute")
  config :gsmlg_storage, :upload_reservation_dir, dir
end

# Reuse the existing TOML-backed public endpoint key for Hologram signing.
if config_env() == :prod and is_nil(System.get_env("SECRET_KEY_BASE")) do
  case Application.get_env(:gsmlg_web, GSMLG.Web.Endpoint, [])[:secret_key_base] do
    key when is_binary(key) -> System.put_env("SECRET_KEY_BASE", key)
    _ -> :ok
  end
end
