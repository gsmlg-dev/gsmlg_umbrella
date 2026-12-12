defmodule GSMLG.Config.TOML do
  @moduledoc "TOML decoding for trusted application configuration through Formata."

  @doc "Decodes trusted configuration and converts table keys to atoms."
  def decode(input, opts \\ []) do
    case Formata.decode(input, :toml, opts) do
      {:ok, config} -> {:ok, atom_keys(config)}
      {:error, errors} -> {:error, Enum.map(errors, &redact_source/1)}
    end
  end

  @doc "Reads and decodes a trusted TOML configuration file."
  def decode_file(path) do
    with {:ok, input} <- File.read(path), do: decode(input, filename: path)
  end

  # The loader and release provider log errors. Parser diagnostics include
  # the offending source line, which may contain credentials.
  defp redact_source(%Formata.Error{} = error) do
    %{error | message: "Invalid TOML configuration", cause: nil, details: %{}}
  end

  defp atom_keys(%_{} = value), do: value

  defp atom_keys(value) when is_map(value) do
    Map.new(value, fn {key, value} -> {String.to_atom(key), atom_keys(value)} end)
  end

  defp atom_keys(value) when is_list(value), do: Enum.map(value, &atom_keys/1)
  defp atom_keys(value), do: value
end
