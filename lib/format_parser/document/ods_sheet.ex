defmodule FormatParser.Document.ODSSheet do
  @moduledoc """
  ODF spreadsheet sheet metadata with arithmetic repeat handling. Counts
  encoded row/cell elements and represented logical dimensions separately.
  Never expands repeats, exposes cell/formula contents, or renders a sheet.
  """
  alias FormatParser.Document.ODFPackage
  @office "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
  @table "urn:oasis:names:tc:opendocument:xmlns:table:1.0"
  @text "urn:oasis:names:tc:opendocument:xmlns:text:1.0"
  @draw "urn:oasis:names:tc:opendocument:xmlns:drawing:1.0"
  @chart "urn:oasis:names:tc:opendocument:xmlns:chart:1.0"
  @xlink "http://www.w3.org/1999/xlink"
  @calcext "urn:org:documentfoundation:names:experimental:calc:xmlns:calcext:1.0"
  @max_repeat 1_000_000_000_000
  @counts %{
    @draw => %{
      "frame" => :frames,
      "image" => :images,
      "object" => :objects,
      "object-ole" => :ole_objects,
      "g" => :drawing_groups,
      "custom-shape" => :shapes,
      "plugin" => :plugins
    },
    @chart => %{"chart" => :charts, "series" => :chart_series},
    @office => %{"annotation" => :annotations, "annotation-end" => :annotation_ends},
    @text => %{"a" => :hyperlinks},
    @table => %{
      "table-source" => :linked_table_sources,
      "dde-link" => :dde_links,
      "table-row-group" => :row_groups,
      "table-column-group" => :column_groups,
      "table-header-rows" => :header_row_groups,
      "table-header-columns" => :header_column_groups
    },
    @calcext => %{"conditional-format" => :conditional_formats, "condition" => :conditional_rules}
  }

  @doc "Creates a sheet accumulator from table attributes and ordered index."
  @spec new(map(), pos_integer()) :: map()
  def new(attrs, index) do
    %{
      index: index,
      name: attrs[{"name", @table}],
      style: attrs[{"style-name", @table}],
      hidden: nil,
      protected: yes?(attrs[{"protected", @table}]),
      protection_key_present: Map.has_key?(attrs, {"protection-key", @table}),
      protection_digest: attrs[{"protection-key-digest-algorithm", @table}],
      print_ranges: attrs[{"print-ranges", @table}],
      print: attrs[{"print", @table}],
      row: nil,
      dimensions: %{
        rows: 0,
        declared_columns: 0,
        max_row_width: 0,
        columns: 0,
        represented_cells: 0,
        occupied_bounds: nil
      },
      counts: %{},
      logical_counts: %{},
      value_types: %{},
      style_usage: %{},
      merges: [],
      matrix_ranges: [],
      columns: [],
      row_descriptors: [],
      references: [],
      annotations: [],
      named_ranges: [],
      named_range_count: 0,
      conditional_formats: [],
      invalid_repeats: 0
    }
  end

  @doc "Processes a sheet event with no expansion or retention of text/cell values."
  @spec event(term(), map()) :: map()
  def event({:start, [{"table-column", @table} | path], attrs}, sheet) do
    if direct_table?(path), do: column(sheet, attrs), else: sheet
  end

  def event({:start, [{"table-row", @table} | path], attrs}, sheet) do
    if direct_table?(path), do: row(sheet, attrs), else: sheet
  end

  def event({:end, [{"table-row", @table} | path]}, %{row: row} = sheet) when is_map(row) do
    if direct_table?(path), do: end_row(sheet), else: sheet
  end

  def event({:start, [{name, @table}, {"table-row", @table} | path], attrs}, %{row: row} = sheet)
      when is_map(row) and name in ["table-cell", "covered-table-cell"] do
    if direct_table?(path), do: cell(sheet, name, attrs), else: sheet
  end

  def event({:start, [{name, @table}, {"named-expressions", @table} | _], attrs}, sheet)
      when name in ["named-range", "named-expression"] do
    %{
      sheet
      | named_ranges: ODFPackage.take(sheet.named_ranges, named(name, attrs), 1024),
        named_range_count: sheet.named_range_count + 1
    }
  end

  def event({:start, [{name, ns} | _], attrs}, sheet) do
    sheet = increment(sheet, :counts, get_in(@counts, [ns, name]), 1)
    field(ns, name, attrs, sheet)
  end

  def event(_, sheet), do: sheet

  # A row/column/cell belongs only to the current top-level spreadsheet
  # table; nested tables in text, annotations or embedded inline objects
  # do not change spreadsheet dimensions.
  defp direct_table?(path), do: Enum.count(path, &(&1 == {"table", @table})) == 1

  defp column(sheet, attrs) do
    {repeat, invalid} = repeat(attrs[{"number-columns-repeated", @table}])

    value = %{
      start_column: sheet.dimensions.declared_columns + 1,
      repeat: repeat,
      style: attrs[{"style-name", @table}],
      default_cell_style: attrs[{"default-cell-style-name", @table}],
      visibility: attrs[{"visibility", @table}] || "visible"
    }

    sheet =
      sheet
      |> increment(:counts, :column_elements, 1)
      |> increment(:logical_counts, :columns, repeat)

    sheet =
      if value.visibility in ["collapse", "filter"],
        do: increment(sheet, :logical_counts, :hidden_columns, repeat),
        else: sheet

    sheet = update_in(sheet, [:dimensions, :declared_columns], &(&1 + repeat))

    %{
      sheet
      | columns: ODFPackage.take(sheet.columns, value, 1024),
        invalid_repeats: sheet.invalid_repeats + invalid
    }
  end

  defp row(sheet, attrs) do
    {repeat, invalid} = repeat(attrs[{"number-rows-repeated", @table}])

    value = %{
      start_row: sheet.dimensions.rows + 1,
      repeat: repeat,
      width: 0,
      style: attrs[{"style-name", @table}],
      default_cell_style: attrs[{"default-cell-style-name", @table}],
      visibility: attrs[{"visibility", @table}] || "visible"
    }

    sheet = increment(sheet, :counts, :row_elements, 1)

    sheet =
      if value.visibility in ["collapse", "filter"],
        do: increment(sheet, :logical_counts, :hidden_rows, repeat),
        else: sheet

    %{sheet | row: value, invalid_repeats: sheet.invalid_repeats + invalid}
  end

  defp end_row(%{row: row} = sheet) do
    dimensions = %{
      sheet.dimensions
      | rows: sheet.dimensions.rows + row.repeat,
        max_row_width: max(sheet.dimensions.max_row_width, row.width),
        represented_cells: sheet.dimensions.represented_cells + row.width * row.repeat
    }

    %{
      sheet
      | dimensions: dimensions,
        row: nil,
        row_descriptors: ODFPackage.take(sheet.row_descriptors, row, 1024)
    }
  end

  defp cell(sheet, name, attrs) do
    {repeat, invalid} = repeat(attrs[{"number-columns-repeated", @table}])
    logical = repeat * sheet.row.repeat
    key = if name == "covered-table-cell", do: :covered_cells, else: :cells
    formula = Map.has_key?(attrs, {"formula", @table})
    type = attrs[{"value-type", @office}]
    style = attrs[{"style-name", @table}]
    sheet = sheet |> increment(:counts, key, 1) |> increment(:logical_counts, key, logical)
    sheet = cell_presence(sheet, attrs, logical, type, style, formula)
    sheet = if type || formula, do: occupied(sheet, repeat), else: sheet
    sheet = spans(sheet, attrs, repeat)

    %{
      sheet
      | row: %{sheet.row | width: sheet.row.width + repeat},
        invalid_repeats: sheet.invalid_repeats + invalid
    }
  end

  defp cell_presence(sheet, attrs, logical, type, style, formula) do
    sheet =
      if formula,
        do:
          sheet
          |> increment(:counts, :formula_elements, 1)
          |> increment(:logical_counts, :formula_cells, logical),
        else: sheet

    sheet =
      if is_binary(type),
        do: increment(sheet, :logical_counts, :typed_cells, logical),
        else: sheet

    sheet =
      if Map.has_key?(attrs, {"content-validation-name", @table}),
        do: increment(sheet, :logical_counts, :validated_cells, logical),
        else: sheet

    %{
      sheet
      | value_types: weighted(sheet.value_types, type, logical),
        style_usage: weighted(sheet.style_usage, style, logical)
    }
  end

  defp occupied(sheet, repeat) do
    row = sheet.row

    bounds = %{
      min_row: row.start_row,
      max_row: row.start_row + row.repeat - 1,
      min_column: row.width + 1,
      max_column: row.width + repeat
    }

    previous = sheet.dimensions.occupied_bounds
    bounds = if previous, do: merge_bounds(previous, bounds), else: bounds
    put_in(sheet, [:dimensions, :occupied_bounds], bounds)
  end

  defp merge_bounds(a, b),
    do: %{
      min_row: min(a.min_row, b.min_row),
      max_row: max(a.max_row, b.max_row),
      min_column: min(a.min_column, b.min_column),
      max_column: max(a.max_column, b.max_column)
    }

  defp spans(sheet, attrs, repeat) do
    sheet = span(sheet, attrs, repeat, :merges, "number-columns-spanned", "number-rows-spanned")

    span(
      sheet,
      attrs,
      repeat,
      :matrix_ranges,
      "number-matrix-columns-spanned",
      "number-matrix-rows-spanned"
    )
  end

  defp span(sheet, attrs, repeat, key, col_key, row_key) do
    {width, invalid_col} = repeat(attrs[{col_key, @table}])
    {height, invalid_row} = repeat(attrs[{row_key, @table}])
    sheet = %{sheet | invalid_repeats: sheet.invalid_repeats + invalid_col + invalid_row}

    if width > 1 or height > 1 do
      value = %{
        start_row: sheet.row.start_row,
        start_column: sheet.row.width + 1,
        row_span: height,
        column_span: width,
        row_repeat: sheet.row.repeat,
        column_repeat: repeat
      }

      sheet |> increment(:counts, key, 1) |> Map.update!(key, &ODFPackage.take(&1, value, 2048))
    else
      sheet
    end
  end

  defp field(@office, "annotation", attrs, sheet),
    do: %{
      sheet
      | annotations:
          ODFPackage.take(
            sheet.annotations,
            %{name: attrs[{"name", @office}] || attrs[{"name", @draw}]},
            512
          )
    }

  defp field(@calcext, "conditional-format", attrs, sheet),
    do: %{
      sheet
      | conditional_formats:
          ODFPackage.take(
            sheet.conditional_formats,
            %{range: attrs[{"target-range-address", @calcext}]},
            1024
          )
    }

  defp field(ns, name, attrs, sheet)
       when (ns == @text and name == "a") or
              (ns == @draw and name in ["image", "object", "object-ole", "plugin", "a"]) or
              (ns == @table and name == "table-source") do
    href = attrs[{"href", @xlink}]
    value = %{kind: name, href: href}

    if is_binary(href),
      do: %{sheet | references: ODFPackage.take(sheet.references, value, 2048)},
      else: sheet
  end

  defp field(_, _, _, sheet), do: sheet

  defp increment(sheet, _, nil, _), do: sheet

  defp increment(sheet, group, key, amount),
    do: update_in(sheet, [group, key], fn n -> (n || 0) + amount end)

  defp weighted(map, key, n) when is_binary(key) and byte_size(key) <= 512 do
    if map_size(map) < 2048 or Map.has_key?(map, key),
      do: Map.update(map, key, n, &(&1 + n)),
      else: map
  end

  defp weighted(map, _, _), do: map

  defp repeat(nil), do: {1, 0}

  defp repeat(value) do
    case ODFPackage.integer(value) do
      n when is_integer(n) and n in 1..@max_repeat -> {n, 0}
      n when is_integer(n) and n > @max_repeat -> {@max_repeat, 1}
      _ -> {1, 1}
    end
  end

  defp yes?(value), do: value in ["true", "1"]

  @doc "Describes named ranges/expressions without returning expression bodies."
  @spec named(binary(), map()) :: map()
  def named(kind, attrs),
    do: %{
      kind: kind,
      name: attrs[{"name", @table}],
      base_cell_address: attrs[{"base-cell-address", @table}],
      range: attrs[{"cell-range-address", @table}],
      usable_as: attrs[{"range-usable-as", @table}]
    }

  @doc "Finalizes sheet dimensions and bounded descriptor lists, including resolved style visibility."
  @spec finish(map(), map(), map()) :: map()
  def finish(sheet, zip, visibility) do
    dimensions =
      Map.put(
        sheet.dimensions,
        :columns,
        max(sheet.dimensions.declared_columns, sheet.dimensions.max_row_width)
      )

    hidden = Map.get(visibility, sheet.style, false)
    result = sheet |> Map.drop([:row]) |> Map.merge(%{dimensions: dimensions, hidden: hidden})

    result =
      Enum.reduce(
        [
          :merges,
          :matrix_ranges,
          :columns,
          :row_descriptors,
          :annotations,
          :named_ranges,
          :conditional_formats
        ],
        result,
        &Map.update!(&2, &1, fn values -> Enum.reverse(values) end)
      )

    Map.update!(result, :references, fn refs ->
      refs |> Enum.reverse() |> Enum.map(&Map.merge(&1, ODFPackage.reference(zip, &1.href)))
    end)
  end
end
