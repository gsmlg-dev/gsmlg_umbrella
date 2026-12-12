defmodule GSMLG.Component.DataGrid do
  @moduledoc """
  A native DuskMoon DataGrid for LiveView lists and streams.
  The caller owns the data, sorting, filtering and pagination.
  """

  use Phoenix.Component

  attr(:id, :string, required: true)
  attr(:label, :string, required: true)
  attr(:data, :any, required: true)
  attr(:stream, :boolean, default: false)
  attr(:row_id, :any, default: nil)
  attr(:class, :any, default: nil)
  attr(:grid_id, :string, default: nil)
  attr(:grid_class, :any, default: nil)
  attr(:compact, :boolean, default: false)
  attr(:empty_message, :string, default: nil)

  slot :col, required: true do
    attr(:label, :string, required: true)
    attr(:header, :any)
    attr(:aria_sort, :string)
    attr(:label_class, :any)
    attr(:class, :any)
  end

  slot(:toolbar)
  slot(:state)
  slot(:pagination)

  def data_grid(assigns) do
    rows =
      if assigns.stream do
        assigns.data
      else
        Enum.map(assigns.data, fn row -> {assigns.row_id && assigns.row_id.(row), row} end)
      end

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <section
      id={@grid_id || "#{@id}-grid"}
      data-grid-id={@id}
      class={["data-grid table-font-13", @compact && "table-compact", @grid_class]}
      aria-label={@label}
    >
      <div :if={@toolbar != []} class="data-grid-toolbar">{render_slot(@toolbar)}</div>
      <div
        :if={@stream || @rows != [] || (@state == [] && is_nil(@empty_message))}
        class="data-grid-viewport"
        tabindex="0"
        role="region"
        aria-label={@label}
      >
        <table id={@id} class={["table table-hover", @class]}>
          <caption class="sr-only">{@label}</caption>
          <thead>
            <tr>
              <th :for={col <- @col} scope="col" aria-sort={col[:aria_sort]} class={col[:label_class]}>
                {col[:header] || col.label}
              </th>
            </tr>
          </thead>
          <tbody id={@stream && "#{@id}-stream-body"} phx-update={@stream && "stream"}>
            <tr :for={{id, row} <- @rows} id={id}>
              <td :for={col <- @col} class={col[:class]} data-label={col.label}>
                {render_slot(col, row)}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      {render_slot(@state)}
      <p
        :if={@empty_message && @state == [] && (@stream || @rows == [])}
        class={["data-grid-state", @stream && "data-grid-stream-empty"]}
        role="status"
      >
        {@empty_message}
      </p>
      <footer :if={@pagination != []} class="data-grid-pagination">{render_slot(@pagination)}</footer>
    </section>
    """
  end
end
