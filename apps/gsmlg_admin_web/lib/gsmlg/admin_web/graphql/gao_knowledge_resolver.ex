defmodule GSMLG.AdminWeb.GaoKnowledgeResolver do
  @moduledoc false

  alias GSMLG.GaoKnowledge
  alias GSMLG.GaoKnowledge.{API, Bundle, Files, Projections}

  def bundles(_, _, _) do
    {:ok, Enum.map(Bundle.configured(), &Map.take(&1, [:id]))}
  end

  def directory(_, args, _) do
    args.bundle
    |> Files.directory_page(args.path, page: args.page, page_size: args.page_size)
    |> result()
  end

  def search(_, args, _) do
    filters = Map.take(args, [:term, :type, :tag])
    args.bundle |> Projections.search_page(filters, args.page, args.page_size) |> result()
  end

  def read(_, args, %{context: %{actor: actor}}) do
    input = args |> Map.reject(fn {_key, value} -> is_nil(value) end) |> API.params()
    actor |> GaoKnowledge.read(input) |> result()
  end

  def edit(_, %{input: input}, %{context: %{actor: actor}}) do
    actor |> GaoKnowledge.edit(API.params(input)) |> result()
  end

  defp result({:ok, value}), do: {:ok, value}

  defp result({:error, reason}) do
    details = API.error(reason)
    {:error, %{message: details.code, extensions: details}}
  end
end
