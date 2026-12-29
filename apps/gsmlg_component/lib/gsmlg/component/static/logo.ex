defmodule GSMLG.Component.Static.Logo do
  @moduledoc "GSMLG site logos from the DuskMoon brand catalog."
  use Phoenix.Component
  use DuskmoonPhoenix.Component

  alias DuskmoonPhoenix.Component.Icon.Original

  def favicon_href(brand) do
    svg = Original.svg_string(brand, variant: "small", width: "32", height: "32")
    "data:image/svg+xml;base64," <> Base.encode64(svg)
  end

  def logo_gsmlg_dev(assigns) do
    ~H"""
    <.dm_icon
      name="brand:gsmlg-dev-lockup"
      variant="mono"
      width="200"
      height="40"
      label="GSMLG.DEV"
    />
    """
  end
end
