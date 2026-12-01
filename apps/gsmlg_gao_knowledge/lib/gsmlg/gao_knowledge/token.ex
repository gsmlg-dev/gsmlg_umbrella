defmodule GSMLG.GaoKnowledge.Token do
  @moduledoc false

  alias Plug.Crypto.MessageVerifier

  def sign(kind, value) do
    with {:ok, key} <- key() do
      data = :erlang.term_to_binary({kind, value}, [:deterministic])
      {:ok, MessageVerifier.sign(data, key)}
    end
  end

  def verify(kind, token) when is_binary(token) and byte_size(token) <= 8_192 do
    with {:ok, key} <- key(),
         {:ok, data} <- MessageVerifier.verify(token, key),
         {^kind, value} <- :erlang.binary_to_term(data, [:safe]) do
      {:ok, value}
    else
      _ -> {:error, :invalid_token}
    end
  end

  def verify(_kind, _token), do: {:error, :invalid_token}

  defp key do
    config = Application.get_env(:gsmlg_admin_web, GSMLG.AdminWeb.Endpoint, [])

    case config[:secret_key_base] do
      secret when is_binary(secret) and byte_size(secret) >= 32 ->
        {:ok, :crypto.mac(:hmac, :sha256, secret, "gsmlg gao knowledge revision v1")}

      _ ->
        {:error, :unavailable}
    end
  end
end
