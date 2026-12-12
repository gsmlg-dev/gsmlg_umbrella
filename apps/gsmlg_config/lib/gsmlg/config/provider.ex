defmodule GSMLG.Config.Provider do
  @moduledoc "Loads TOML application tables through Formata during release boot."

  @behaviour Config.Provider

  @impl true
  def init(opts) do
    opts |> Keyword.fetch!(:path) |> Config.Provider.validate_config_path!()
    opts
  end

  @impl true
  def load(config, opts) do
    path = opts |> Keyword.fetch!(:path) |> Config.Provider.resolve_config_path!()

    case GSMLG.Config.TOML.decode_file(path) do
      {:ok, data} ->
        data = GSMLG.Config.Transforms.apply_pipeline(data, Keyword.get(opts, :transforms, []))

        application_config =
          for {app, table} <- data, is_map(table) and not is_struct(table) do
            {app, keywords(table)}
          end

        Config.Reader.merge(config, application_config)

      {:error, reason} ->
        raise ArgumentError, "Failed to load TOML configuration #{path}: #{inspect(reason)}"
    end
  end

  defp keywords(%_{} = value), do: value
  defp keywords(value) when is_map(value), do: Enum.map(value, fn {k, v} -> {k, keywords(v)} end)
  defp keywords(value), do: value
end
