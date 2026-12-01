defmodule GSMLG.GaoKnowledge.Path do
  @moduledoc "Exact bundle-relative keys and the OKF file naming conventions."

  @spec validate(term()) :: {:ok, String.t()} | {:error, :invalid_path}
  def validate(path) when is_binary(path) do
    with true <- String.valid?(path),
         false <- String.contains?(path, ["\\", <<0>>]),
         false <- Regex.match?(~r/\A[A-Za-z]:/, path),
         false <- Enum.any?(segments(path), &(&1 in ["", ".", ".."])) do
      {:ok, path}
    else
      _ -> {:error, :invalid_path}
    end
  end

  def validate(_), do: {:error, :invalid_path}

  @doc "Whether any component is outside the visible OKF bundle."
  @spec excluded?(String.t()) :: boolean()
  def excluded?(path), do: Enum.any?(segments(path), &String.starts_with?(&1, "."))

  @doc "Classifies a validated path without inspecting object bytes."
  @spec format(String.t()) :: :markdown | :index | :log | :asset | :excluded
  def format(path) do
    cond do
      excluded?(path) -> :excluded
      List.last(segments(path)) == "index.md" -> :index
      List.last(segments(path)) == "log.md" -> :log
      String.ends_with?(path, ".md") -> :markdown
      true -> :asset
    end
  end

  @doc "Returns the literal supporting directory prefix for a visible Markdown path, including reserved files."
  @spec supporting_directory(term()) :: String.t() | nil
  def supporting_directory(path) do
    with {:ok, ^path} <- validate(path),
         kind when kind in [:markdown, :index, :log] <- format(path) do
      without_markdown_suffix(path) <> "/"
    else
      _ -> nil
    end
  end

  @doc false
  def without_markdown_suffix(path), do: binary_part(path, 0, byte_size(path) - 3)

  @doc false
  def segments(path), do: :binary.split(path, "/", [:global])
end
