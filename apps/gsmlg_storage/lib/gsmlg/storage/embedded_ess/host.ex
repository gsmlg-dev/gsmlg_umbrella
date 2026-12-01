defmodule GSMLG.Storage.EmbeddedESS.Host do
  @moduledoc false
  use Supervisor

  alias ExStorageService.Context

  def start_link(%{listener_ip: ip, listener_port: port}) do
    with {:ok, address} <- :inet.parse_address(String.to_charlist(ip)),
         {:ok, %Context{config: %{auto_start: false}} = context} <- Context.default(),
         {:ok, _} <- Application.ensure_all_started(:ex_storage_service_s3) do
      Supervisor.start_link(__MODULE__, {context, address, port}, name: __MODULE__)
    else
      {:ok, %Context{}} -> {:error, :ess_auto_start_must_be_disabled}
      {:error, _} = error -> error
    end
  end

  @impl true
  def init({context, address, port}) do
    [{Gaoxy.HTTP, options}] = ExStorageServiceS3.Application.children(enabled: true, port: port)

    children = [
      {ExStorageService, context.config},
      {Gaoxy.HTTP, Keyword.put(options, :ip, address)}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
