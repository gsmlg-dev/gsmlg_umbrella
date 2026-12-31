defmodule GSMLG.Storage.EmbeddedESS.Host do
  @moduledoc false
  use Supervisor
  require Logger

  alias ExStorageService.Context
  alias ExStorageService.Metadata.FilesystemNamespace

  def start_link(%{listener_ip: ip, listener_port: port} = settings) do
    with {:ok, address} <- :inet.parse_address(String.to_charlist(ip)),
         {:ok, buckets} <- dedicated_buckets(settings),
         {:ok, %Context{config: %{auto_start: false}} = context} <- Context.default(),
         {:ok, _} <- Application.ensure_all_started(:ex_storage_service_s3) do
      Supervisor.start_link(__MODULE__, {context, address, port, buckets}, name: __MODULE__)
    else
      {:ok, %Context{}} -> {:error, :ess_auto_start_must_be_disabled}
      {:error, _} = error -> error
    end
  end

  @impl true
  def init({context, address, port, buckets}) do
    [{Gaoxy.HTTP, options}] = ExStorageServiceS3.Application.children(enabled: true, port: port)

    # H1 funds four receive buffers per active request. At 512 KiB this
    # covers ESS's 1 MiB logical read and its final copy. SDK source blocks
    # and Gaoxy reads stay at most 64 KiB, independent of the object size.
    options =
      Keyword.update!(options, :http_limits, fn limits ->
        # HTTP/1 also caps response chunks at max_read_chunk. Align with
        # the SDK block to reduce admission calls during parallel reads.
        limits = Map.put_new(limits, :max_buffer_bytes, 512 * 1024)
        Map.put_new(limits, :max_read_chunk, min(limits.max_buffer_bytes, 64 * 1024))
      end)

    children = [
      {ExStorageService, context.config},
      %{id: FilesystemNamespace, start: {__MODULE__, :prepare_namespaces, [buckets]}},
      {Gaoxy.HTTP, Keyword.put(options, :ip, address)}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp dedicated_buckets(%{namespace_policy: "dedicated-bucket", bundles: bundles}) do
    buckets =
      Enum.group_by(bundles, & &1.bucket, &String.replace_suffix(&1.prefix, "/", ""))

    {:ok, Enum.sort(buckets)}
  end

  defp dedicated_buckets(%{bundles: [_ | _]}), do: {:error, :namespace_policy_required}
  defp dedicated_buckets(_listener_without_bundles), do: {:ok, []}

  @doc false
  def prepare_namespaces(buckets) do
    with {:ok, _status} <- ExStorageService.Cluster.Readiness.await(await_timeout: 120_000) do
      activate_namespaces(buckets)
    end
  end

  defp activate_namespaces(buckets) do
    Enum.reduce_while(buckets, :ignore, fn {bucket, directories}, :ignore ->
      case prepare_namespace(bucket, Enum.reject(directories, &(&1 == ""))) do
        :ok ->
          {:cont, :ignore}

        {:error, reason} ->
          {:halt, {:error, {:namespace_setup_failed, bucket, reason}}}
      end
    end)
  end

  defp prepare_namespace(bucket, directories) do
    case FilesystemNamespace.enable(bucket, directories: directories) do
      {:error, {:filesystem_namespace_conflicts, diagnostics}} = conflict ->
        # Reservation validation can fail before ESS installs any policy.
        with {:ok, %{state: :pending, directories: reserved}} <-
               FilesystemNamespace.status(bucket),
             true <- Enum.all?(directories, &(&1 in reserved)) do
          Logger.warning(
            "Gao Knowledge bucket #{bucket} has #{length(diagnostics)} namespace conflicts. " <>
              "Object publication is fenced pending operator remediation."
          )

          :ok
        else
          {:error, _} = error -> error
          _ -> conflict
        end

      result ->
        result
    end
  end
end
