defmodule GSMLG.Storage.UploadDisk do
  @moduledoc """
  Per-node byte admission for private staging directories. Only metadata
  crosses the server. Callers own their file descriptors and backpressure.

  An empty sidecar records each promise before the first byte is written.
  Browser promises survive restarts until expiry. The registry identifies
  live local owners and transfers when this worker restarts.
  """
  use GenServer

  alias GSMLG.Storage.UploadSlots

  @marker ~r/\A\.gsmlg-([a-f0-9-]{36})\.(\d+)\.(\d+)\z/
  @sweep_ms 30_000
  @max_files 1024
  @gib 1024 * 1024 * 1024

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def reservation_dir do
    Application.get_env(
      :gsmlg_storage,
      :upload_reservation_dir,
      Path.join(System.tmp_dir!(), "gsmlg-storage-uploads")
    )
    |> Path.expand()
  end

  defp staging_dir do
    root = System.get_env("PLUG_TMPDIR") || System.tmp_dir!()

    Application.get_env(:gsmlg_storage, :upload_staging_dir, Path.join(root, "gsmlg-staging"))
    |> Path.expand()
  end

  def create(size) when is_integer(size) and size >= 0 do
    path = Path.join(staging_dir(), Ecto.UUID.generate())
    {:ok, _} = Registry.register(UploadSlots, {:stage, path}, nil)

    case call({:create, path, size, 0}) do
      :ok ->
        {:ok, path}

      error ->
        Registry.unregister(UploadSlots, {:stage, path})
        error
    end
  end

  def temporary(size, fun) do
    with {:ok, path} <- create(size) do
      try do
        fun.(path)
      after
        remove(path)
      end
    end
  end

  def reserve(id, size, expires_at) when is_integer(size) and size >= 0 do
    with {:ok, ^id} <- Ecto.UUID.cast(id),
         expiry = DateTime.to_unix(expires_at, :millisecond),
         true <- expiry > now() do
      call({:create, Path.join(reservation_dir(), id), size, expiry})
    else
      _ -> {:error, :invalid_upload_reservation}
    end
  end

  def remove(path) do
    result = call({:remove, path})
    Registry.unregister(UploadSlots, {:stage, path})
    result
  end

  # A pending cancellation must not free bytes under an active reader.
  def hold(path, fun) do
    case Registry.register(UploadSlots, {:hold, path}, nil) do
      {:ok, _} ->
        try do
          with :ok <- call({:hold, path}), do: fun.()
        after
          call({:unhold, path})
          Registry.unregister(UploadSlots, {:hold, path})
        end

      {:error, _} ->
        {:error, :upload_busy}
    end
  end

  def stats, do: call(:stats)

  defp call(request), do: GenServer.call(__MODULE__, request, :infinity)

  def write(path, io, bytes) do
    with :ok <- call({:check, path, IO.iodata_length(bytes)}) do
      case :file.write(io, bytes) do
        {:error, reason} when reason in [:enospc, :edquot] -> {:error, :upload_capacity}
        result -> result
      end
    end
  end

  @impl true
  def init(_) do
    files =
      [staging_dir(), reservation_dir()]
      |> Enum.uniq()
      |> Enum.reduce(%{}, &recover/2)

    schedule()
    {:ok, %{files: sweep(files), rejected: 0}}
  end

  @impl true
  def handle_call({:create, path, size, expiry}, {pid, _}, state) do
    dir = Path.dirname(path)
    owner = if expiry == 0, do: pid

    with :ok <- ensure_directory(dir),
         {:ok, device} <- device(dir),
         :ok <- admit(state.files, device, dir, size, 1),
         marker = Path.join(dir, ".gsmlg-#{Path.basename(path)}.#{size}.#{expiry}"),
         :ok <- create_pair(path, marker) do
      file = entry(marker, device, size, expiry, owner, nil, now())
      {:reply, :ok, put_in(state, [:files, path], file)}
    else
      {:error, _reason} -> reject(state)
    end
  end

  # Recheck shared free space during long transfers, without running df per chunk.
  def handle_call({:check, path, bytes}, {pid, _}, state) do
    file = state.files[path]
    current = System.monotonic_time(:millisecond)

    cond do
      is_nil(file) or file.remove or expired?(file) or not writer?(file, pid) ->
        {:reply, {:error, :upload_write_failed}, state}

      file.remaining < bytes ->
        {:reply, {:error, :upload_too_large}, state}

      current >= file.next_probe or file.window < bytes ->
        case admit(state.files, file.device, Path.dirname(path), 0, 0) do
          :ok ->
            checked = %{file | next_probe: current + 1000, window: 4 * 1024 * 1024}
            allow_write(state, path, checked, bytes)

          _ ->
            reject(state)
        end

      true ->
        allow_write(state, path, file, bytes)
    end
  end

  def handle_call({:hold, path}, {pid, _}, state) do
    case state.files[path] do
      %{remove: false, holder: nil} = file ->
        if expired?(file) do
          {:reply, {:error, :upload_read_failed}, state}
        else
          {:reply, :ok, put_in(state, [:files, path, :holder], monitor(pid))}
        end

      _ ->
        {:reply, {:error, :upload_read_failed}, state}
    end
  end

  def handle_call({:unhold, path}, {pid, _}, state) do
    case state.files[path] do
      %{holder: {^pid, ref}} = file ->
        Process.demonitor(ref, [:flush])
        files = settle(state.files, path, %{file | holder: nil})
        {:reply, :ok, %{state | files: files}}

      _ ->
        {:reply, :ok, state}
    end
  end

  def handle_call({:remove, path}, _, state) do
    case state.files[path] do
      nil ->
        {:reply, {:error, :enoent}, state}

      file ->
        files = settle(state.files, path, %{file | remove: true})

        result =
          if is_nil(file.holder) and Map.has_key?(files, path),
            do: {:error, :upload_cleanup_failed},
            else: :ok

        {:reply, result, %{state | files: files}}
    end
  end

  def handle_call(:stats, _, state) do
    {:reply, %{devices: usage(state.files), rejected: state.rejected}, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state) do
    files =
      Enum.reduce(state.files, state.files, fn
        {path, %{owner: {_, ^ref}} = file}, acc ->
          settle(acc, path, %{file | owner: nil, remove: true})

        {path, %{holder: {_, ^ref}} = file}, acc ->
          settle(acc, path, %{file | holder: nil})

        _, acc ->
          acc
      end)

    {:noreply, %{state | files: files}}
  end

  def handle_info(:sweep, state) do
    files = sweep(state.files)

    for {device, metrics} <- usage(files),
        do: :telemetry.execute([:gsmlg, :storage, :upload_disk], metrics, %{device: device})

    schedule()
    {:noreply, %{state | files: files}}
  end

  defp reject(state) do
    :telemetry.execute([:gsmlg, :storage, :upload_disk, :rejected], %{count: 1}, %{})
    {:reply, {:error, :upload_capacity}, %{state | rejected: state.rejected + 1}}
  end

  defp writer?(%{owner: {pid, _}}, pid), do: true
  defp writer?(%{holder: {pid, _}}, pid), do: true
  defp writer?(_, _), do: false

  defp allow_write(state, path, file, bytes) do
    file = %{file | window: file.window - bytes, remaining: file.remaining - bytes}
    {:reply, :ok, put_in(state, [:files, path], file)}
  end

  defp schedule, do: Process.send_after(self(), :sweep, @sweep_ms)
  defp now, do: System.system_time(:millisecond)
  defp expired?(file), do: file.expiry > 0 and file.expiry <= now()

  defp sweep(files) do
    Enum.reduce(files, files, fn {path, file}, acc -> settle(acc, path, file) end)
  end

  defp settle(files, path, file) do
    if (file.remove or expired?(file)) and is_nil(file.holder) do
      with :ok <- unlink(path), :ok <- unlink(file.marker) do
        if file.owner, do: Process.demonitor(elem(file.owner, 1), [:flush])
        Map.delete(files, path)
      else
        _ -> Map.put(files, path, %{file | remove: true})
      end
    else
      Map.put(files, path, file)
    end
  end

  defp unlink(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  defp entry(marker, device, size, expiry, owner, holder, started) do
    %{
      marker: marker,
      device: device,
      size: size,
      remaining: size,
      expiry: expiry,
      started: started,
      next_probe: System.monotonic_time(:millisecond) + 1000,
      window: 4 * 1024 * 1024,
      owner: monitor(owner),
      holder: monitor(holder),
      remove: expiry == 0 and is_nil(owner)
    }
  end

  defp monitor(nil), do: nil
  defp monitor(pid), do: {pid, Process.monitor(pid)}

  defp registered(kind, path) do
    case Registry.lookup(UploadSlots, {kind, path}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  defp recover(dir, files) do
    :ok = ensure_directory(dir)
    {:ok, device} = device(dir)

    Enum.reduce(File.ls!(dir), files, fn name, acc ->
      case Regex.run(@marker, name) do
        [_, id, size, expiry] ->
          path = Path.join(dir, id)
          marker = Path.join(dir, name)
          started = File.stat!(marker, time: :posix).mtime * 1000

          file =
            entry(
              marker,
              device,
              String.to_integer(size),
              String.to_integer(expiry),
              registered(:stage, path),
              registered(:hold, path),
              started
            )

          case File.lstat(path) do
            {:ok, %{type: :regular, size: written}} ->
              Map.put(acc, path, %{file | remaining: file.size - written})

            _ ->
              Map.put(acc, path, %{file | remove: true})
          end

        _ ->
          acc
      end
    end)
  end

  defp ensure_directory(dir) do
    case File.mkdir(dir) do
      :ok ->
        File.chmod(dir, 0o700)

      {:error, :eexist} ->
        :ok

      {:error, :enoent} ->
        with :ok <- File.mkdir_p(Path.dirname(dir)), do: ensure_directory(dir)

      error ->
        error
    end
  end

  defp device(dir) do
    case File.lstat(dir) do
      {:ok, %{type: :directory, major_device: dev, access: :read_write, mode: mode}}
      when Bitwise.band(mode, 0o022) == 0 ->
        {:ok, dev}

      _ ->
        {:error, :bad_directory}
    end
  end

  defp create_pair(path, marker) do
    with :ok <- File.write(marker, "", [:exclusive, :sync]) do
      case File.write(path, "", [:exclusive]) do
        :ok ->
          case File.chmod(path, 0o600) do
            :ok ->
              :ok

            error ->
              unlink(path)
              unlink(marker)
              error
          end

        error ->
          unlink(marker)
          error
      end
    end
  end

  @empty %{reserved: 0, written: 0, count: 0, oldest_ms: 0}
  defp usage(files) do
    Enum.reduce(files, %{}, fn {path, file}, acc ->
      stats = Map.get(acc, file.device, @empty)

      bytes =
        case File.stat(path) do
          {:ok, %{size: size}} -> min(size, file.size)
          _ -> 0
        end

      Map.put(acc, file.device, %{
        reserved: stats.reserved + file.size,
        written: stats.written + bytes,
        count: stats.count + 1,
        oldest_ms: max(stats.oldest_ms, now() - file.started)
      })
    end)
  end

  defp admit(files, device, dir, size, extra_files) do
    stats = Map.get(usage(files), device, @empty)
    max_bytes = Application.get_env(:gsmlg_storage, :upload_disk_bytes, 8 * @gib)
    floor = Application.get_env(:gsmlg_storage, :upload_disk_min_free_bytes, div(@gib, 4))
    pending = stats.reserved - stats.written

    if stats.count + extra_files <= @max_files and stats.reserved + size <= max_bytes and
         pending + size + floor <= available(dir) do
      :ok
    else
      {:error, :upload_capacity}
    end
  end

  defp available(dir) do
    # Use argv directly. Only the mount's available 1 KiB blocks matter.
    with {output, 0} <-
           System.cmd("df", ["-Pk", dir], env: [{"LC_ALL", "C"}], stderr_to_stdout: true),
         [_, blocks] <- Regex.run(~r/\s(\d+)\s+\d+%\s/, output) do
      String.to_integer(blocks) * 1024
    else
      _ -> -1
    end
  rescue
    ErlangError -> -1
  end
end
