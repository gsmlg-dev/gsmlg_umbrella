defmodule GSMLG.AdminWeb.GaoKnowledgeSchema do
  @moduledoc "Admin-only queries and guarded edits for the configured file library."

  use Absinthe.Schema

  alias GSMLG.AdminWeb.GaoKnowledgeResolver

  query do
    field :bundles, non_null(list_of(non_null(:bundle))) do
      resolve(&GaoKnowledgeResolver.bundles/3)
    end

    @desc "Direct visible children in ESS. Page sizes are 10, 25, 50, 100 or 200."
    field :directory, :directory_page do
      arg(:bundle, non_null(:string))
      arg(:path, :string, default_value: "")
      arg(:page, :integer, default_value: 1)
      arg(:page_size, :integer, default_value: 50)
      complexity(fn _, child -> 50 + child end)
      resolve(&GaoKnowledgeResolver.directory/3)
    end

    @desc "Search projected Markdown by text, type or tag. Read a hit to obtain its current revision."
    field :search, :search_page do
      arg(:bundle, non_null(:string))
      arg(:term, :string, default_value: "")
      arg(:type, :string, default_value: "")
      arg(:tag, :string, default_value: "")
      arg(:page, :integer, default_value: 1)
      arg(:page_size, :integer, default_value: 50)
      complexity(fn _, child -> 50 + child end)
      resolve(&GaoKnowledgeResolver.search/3)
    end

    @desc "Read exact UTF-8 text. Continue with only bundle, path and cursor."
    field :read, :read_page do
      arg(:bundle, non_null(:string))
      arg(:path, non_null(:string))
      arg(:revision, :string)
      arg(:start_line, :integer)
      arg(:line_count, :integer)
      arg(:max_bytes, :integer)
      arg(:cursor, :string)
      complexity(fn _, child -> 100 + child end)
      resolve(&GaoKnowledgeResolver.read/3)
    end
  end

  mutation do
    @desc "Replace unique, non-overlapping text spans at the expected revision. Retry with identical input."
    field :edit, :edit_result do
      arg(:input, non_null(:edit_input))
      complexity(fn _, child -> 200 + child end)
      resolve(&GaoKnowledgeResolver.edit/3)
    end
  end

  object :bundle do
    field(:id, non_null(:string))
  end

  object :directory_page do
    field(:directories, non_null(list_of(non_null(:string))))
    field(:files, non_null(list_of(non_null(:string))))
    field(:page, non_null(:integer))
    field(:page_size, non_null(:integer))
    field(:total_entries, non_null(:integer))
    field(:total_pages, non_null(:integer))
    field(:snapshot, non_null(:string))
  end

  object :search_page do
    field(:page, non_null(:integer))
    field(:total, non_null(:integer))
    field(:results, non_null(list_of(non_null(:search_hit))))
  end

  object :search_hit do
    field(:path, non_null(:string))
    field(:title, :string)
    field(:kind, non_null(:string))
  end

  object :read_page do
    field(:revision, non_null(:string))
    field(:cursor, :string)
    field(:version_id, non_null(:string))
    field(:digest, non_null(:string))
    field(:size, non_null(:integer))
    field(:text, non_null(:string))
    field(:byte_count, non_null(:integer))
    field(:start_byte, non_null(:integer))
    field(:end_byte, non_null(:integer))
    field(:start_line, non_null(:integer))
    field(:end_line, non_null(:integer))
    field(:truncated, non_null(:boolean))
    field(:diagnostics, non_null(list_of(non_null(:diagnostic))))
    field(:diagnostics_truncated, non_null(:boolean))
    field(:diagnostics_omitted, non_null(:boolean))
  end

  object :diagnostic do
    field(:code, non_null(:string))
    field(:message, :string)
    field(:field, list_of(:string))
    field(:location, :location)
  end

  object :location do
    field(:line, :integer)
    field(:column, :integer)
  end

  input_object :edit_input do
    field(:bundle, non_null(:string))
    field(:path, non_null(:string))
    field(:expected_revision, non_null(:string))
    field(:request_id, non_null(:string))
    field(:edits, non_null(list_of(non_null(:replacement_input))))
  end

  input_object :replacement_input do
    field(:old_text, non_null(:string))
    field(:new_text, non_null(:string))
  end

  object :edit_result do
    field(:committed, non_null(:boolean))
    field(:changed, non_null(:boolean))
    field(:operation_id, non_null(:id))
    field(:version_id, non_null(:string))
    field(:revision, :string)
    field(:fresh_read_required, non_null(:boolean))
    field(:index_state, non_null(:string))
    field(:indexed_revision, :string)
    field(:semantic_index, non_null(:semantic_index))
    field(:summary, non_null(:edit_summary))
  end

  object :semantic_index do
    field(:status, non_null(:string))
    field(:desired_revision, :string)
    field(:indexed_revision, :string)
    field(:error, :string)
  end

  object :edit_summary do
    field(:before_bytes, non_null(:integer))
    field(:after_bytes, non_null(:integer))
    field(:replacement_count, non_null(:integer))
    field(:diagnostics, non_null(list_of(non_null(:diagnostic))))
    field(:diagnostics_truncated, :boolean)
  end

  # A fresh receipt can contain atom keys. JSONB replays always have string keys.
  def middleware(stack, field, %{identifier: type} = object)
      when type in [:edit_result, :edit_summary, :diagnostic, :location] do
    lookup = {{__MODULE__, :receipt_field}, field.identifier}
    Absinthe.Schema.replace_default(stack, lookup, field, object)
  end

  def middleware(stack, _field, _object), do: stack

  def receipt_field(%{source: source} = resolution, key) do
    value = Map.get(source, key, Map.get(source, Atom.to_string(key)))
    Absinthe.Resolution.put_result(resolution, {:ok, value})
  end
end
