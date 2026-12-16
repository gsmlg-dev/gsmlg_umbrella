if Mix.env() != :dev do
  raise "The local knowledge library requires MIX_ENV=dev"
end

case System.get_env("GSMLG_DEV_NODE_MODE", "named") do
  "standalone" ->
    :nonode@nohost = node()
    Application.put_env(:gsmlg, :node_identity_locked, true)

  "named" ->
    unless Node.alive?(), do: raise("The development node must be named before Mix starts")

  _ ->
    raise "GSMLG_DEV_NODE_MODE must be named or standalone"
end

Application.put_env(:gsmlg, :node_lifecycle_locked, true)

# A request-time purge can unload the ESS adapter in the middle of a scan.
# Restart this process for store changes. Keep both web apps hot-reloadable.
reloadable = Map.keys(Mix.Project.apps_paths()) -- [:gsmlg_storage, :gsmlg_gao_knowledge]

for {app, endpoint} <- [
      {:gsmlg_web, GSMLG.Web.Endpoint},
      {:gsmlg_admin_web, GSMLG.AdminWeb.Endpoint}
    ] do
  config = Application.fetch_env!(app, endpoint)
  Application.put_env(app, endpoint, Keyword.put(config, :reloadable_apps, reloadable))
end

case System.get_env("GSMLG_DEV_STORAGE_CLEANUP_ENABLED", "true") do
  "true" -> :ok
  "false" -> Application.put_env(:gsmlg_storage, :cleanup_enabled, false)
  _ -> raise "GSMLG_DEV_STORAGE_CLEANUP_ENABLED must be true or false"
end

{:ok, _applications} = Application.ensure_all_started(:gsmlg_gao_knowledge)

if Application.get_env(:gsmlg_storage, :cleanup_enabled, true) == false do
  nil = Process.whereis(GSMLG.Storage.CleanupWorker)
  IO.puts("Local development storage cleanup is disabled.")
end

settings = GSMLG.GaoKnowledge.Bundle.settings()

unless settings[:enabled] and GSMLG.GaoKnowledge.Bundle.configured() != [] do
  raise "The development server requires an enabled local Gao Knowledge library"
end

GSMLG.GaoKnowledge.Bundle.configured()
|> Enum.map(& &1.bucket)
|> Enum.uniq()
|> Enum.each(fn bucket ->
  case ExStorageService.Metadata.create_bucket(bucket) do
    :ok -> :ok
    {:error, :bucket_exists} -> :ok
    {:error, reason} -> raise "Cannot prepare the local knowledge bucket: #{inspect(reason)}"
  end

  # The host validates and activates each namespace before starting its listener.
  case ExStorageService.Metadata.FilesystemNamespace.status(bucket) do
    {:ok, %{state: :active}} -> :ok
    result -> raise "Local knowledge namespace is not active: #{inspect(result)}"
  end
end)

# Mix restarts Logger while starting the remaining apps; retain the runtime level.
Application.put_env(:logger, :level, Logger.level())
Mix.Task.run("service.run")
