defmodule GSMLG.GaoKnowledge.DirectoryIndex do
  @moduledoc """
  Bounded, disposable pages of direct ESS children. A key includes the exact
  backend, directory prefix and ESS listing revision. Only the requested slice
  crosses the process boundary on a hit. Cold scans run in the caller.
  """
  use GenServer

  @max_directories 64
  @max_entries 50_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  def page(key, number, size, kind, load) do
    case GenServer.call(__MODULE__, {:get, key, number, size, kind}) do
      :miss ->
        with {:ok, files, directories} <- load.() do
          entries = List.to_tuple(Enum.map(directories, &{&1, nil}) ++ Enum.sort(files))
          index = {entries, length(directories)}
          count = tuple_size(entries)
          :telemetry.execute([:gsmlg, :gao_knowledge, :directory_built], %{count: count}, %{})
          if count <= @max_entries, do: GenServer.cast(__MODULE__, {:put, key, index})
          slice(index, number, size, kind)
        end

      result ->
        result
    end
  end

  @impl true
  def init(_), do: {:ok, []}

  @impl true
  def handle_call({:get, key, number, size, kind}, _from, cache) do
    case List.keytake(cache, key, 0) do
      nil -> {:reply, :miss, cache}
      {{_, index} = item, rest} -> {:reply, slice(index, number, size, kind), [item | rest]}
    end
  end

  @impl true
  def handle_cast({:put, {backend, prefix, _} = key, index}, cache) do
    rest =
      Enum.reject(cache, fn {{id, directory, _}, _} -> id == backend and directory == prefix end)

    {:noreply, trim([{key, index} | rest], @max_entries, @max_directories)}
  end

  defp trim([{_, {entries, _}} = item | rest], budget, remaining)
       when remaining > 0 and tuple_size(entries) <= budget,
       do: [item | trim(rest, budget - tuple_size(entries), remaining - 1)]

  defp trim(_, _, _), do: []

  defp slice({entries, directory_count}, number, size, kind) do
    count = tuple_size(entries)
    {offset, total} = bounds(kind, count, directory_count)
    pages = max(1, div(total + size - 1, size))
    number = min(number, pages)
    start = offset + (number - 1) * size
    stop = min(start + size, offset + total) - 1
    rows = for i <- start..stop//1, do: elem(entries, i)
    {directories, files} = Enum.split_while(rows, &is_nil(elem(&1, 1)))

    {:ok,
     %{
       directories: Enum.map(directories, &elem(&1, 0)),
       files: Enum.map(files, &elem(&1, 0)),
       file_details: Map.new(files),
       page: number,
       page_size: size,
       total_entries: total,
       total_pages: pages
     }}
  end

  defp bounds(:all, count, _directories), do: {0, count}
  defp bounds(:directories, _count, directories), do: {0, directories}
  defp bounds(:files, count, directories), do: {directories, count - directories}
end
