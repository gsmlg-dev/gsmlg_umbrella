defmodule GSMLG.AdminWeb.BrowserAPI.ByteRange do
  @moduledoc false

  defdelegate parse(headers, size), to: GSMLG.Storage.ByteRange
  defdelegate chunks(first, last, chunk_size), to: GSMLG.Storage.ByteRange
end
