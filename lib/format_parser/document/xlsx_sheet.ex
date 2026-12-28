defmodule FormatParser.Document.XLSXSheet do
  @moduledoc """
  Structural sheet metadata and bounded related table/drawing/chart/pivot
  descriptors. Does not read cell or chart-series values, formula text,
  validation formulas, comments, passwords or embedded data.
  """
  alias FormatParser.Document.{OPC, OPCZIP, XLSXStructure}

  @sheet [
    "http://schemas.openxmlformats.org/spreadsheetml/2006/main",
    "http://purl.oclc.org/ooxml/spreadsheetml/main"
  ]
  @chart [
    "http://schemas.openxmlformats.org/drawingml/2006/chart",
    "http://purl.oclc.org/ooxml/drawingml/chart"
  ]
  @drawing [
    "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing",
    "http://purl.oclc.org/ooxml/drawingml/spreadsheetDrawing"
  ]
  @counts %{
    "row" => :rows,
    "c" => :cells,
    "f" => :formulas,
    "v" => :cached_value_elements,
    "is" => :inline_strings,
    "mergeCell" => :merged_ranges,
    "hyperlink" => :hyperlinks,
    "dataValidation" => :validations,
    "conditionalFormatting" => :conditional_formats,
    "cfRule" => :conditional_rules,
    "tablePart" => :table_parts,
    "drawing" => :drawings,
    "legacyDrawing" => :legacy_drawings,
    "pivotTable" => :pivot_tables,
    "rowBreaks" => :row_break_groups,
    "colBreaks" => :column_break_groups,
    "brk" => :breaks,
    "oleObject" => :embedded_objects,
    "control" => :controls
  }
  @settings [
    "sheetPr",
    "sheetFormatPr",
    "sheetProtection",
    "pageMargins",
    "pageSetup",
    "printOptions",
    "autoFilter",
    "sheetCalcPr",
    "dimension"
  ]
  @protection ~w(sheet objects scenarios formatCells formatColumns formatRows insertColumns insertRows insertHyperlinks deleteColumns deleteRows selectLockedCells sort autoFilter pivotTables selectUnlockedCells)

  @doc "Reads ordered workbook sheet descriptors and existing internal sheet relationships."
  @spec read(map(), list(), list()) :: {list(), map()}
  def read(zip, sheets, _workbook_rels), do: Enum.map_reduce(sheets, zip, &read_sheet/2)

  defp read_sheet(%{part: nil} = sheet, zip) do
    {Map.merge(sheet, %{structure: nil, relationships: [], related_parts: %{}, complete: false}),
     OPCZIP.warn(zip, {sheet.name, :unresolved_sheet})}
  end

  defp read_sheet(sheet, zip) do
    initial = %{
      root: nil,
      dimension: nil,
      counts: %{},
      cell_types: %{},
      style_ids: %{},
      bounds: nil,
      settings: %{},
      views: [],
      columns: [],
      merges: [],
      validations: [],
      conditional_formats: [],
      hyperlinks: [],
      hidden_rows: 0,
      hidden_column_ranges: 0
    }

    previous_warnings = zip.warnings
    {value, zip} = OPC.xml(zip, sheet.part, initial, &sheet_event/2)
    {rels, zip} = OPC.relationships(zip, sheet.part)
    {related, zip} = related_parts(zip, rels)
    # A bad root is not a complete sheet even if it is well-formed XML.
    valid_root =
      value.root in ["worksheet", "chartsheet", "dialogsheet", "macrosheet", "intlMacrosheet"]

    complete = valid_root and previous_warnings == zip.warnings
    zip = if valid_root, do: zip, else: OPCZIP.warn(zip, {sheet.part, :invalid_sheet_root})

    value =
      reverse_lists(value, [
        :views,
        :columns,
        :merges,
        :validations,
        :conditional_formats,
        :hyperlinks
      ])

    {Map.merge(sheet, %{
       structure: value,
       relationships: rels,
       related_parts: related,
       complete: complete
     }), zip}
  end

  defp reverse_lists(value, keys),
    do: Enum.reduce(keys, value, &Map.update!(&2, &1, fn list -> Enum.reverse(list) end))

  defp sheet_event({:start, [{root, ns}], _}, acc) when ns in @sheet, do: %{acc | root: root}

  defp sheet_event({:start, [{name, ns} | _], attrs}, acc) when ns in @sheet do
    acc = increment(acc, @counts[name])
    sheet_field(name, attrs, acc)
  end

  defp sheet_event(_, acc), do: acc

  defp increment(acc, nil), do: acc
  defp increment(acc, key), do: update_in(acc, [:counts, key], fn n -> (n || 0) + 1 end)

  defp sheet_field("c", attrs, acc) do
    type = attrs[{"t", nil}] || "n"
    style = attrs[{"s", nil}] || "0"

    acc = %{
      acc
      | cell_types: histogram(acc.cell_types, type),
        style_ids: histogram(acc.style_ids, style)
    }

    %{acc | bounds: bounds(acc.bounds, attrs[{"r", nil}])}
  end

  defp sheet_field("row", attrs, acc) do
    if attrs[{"hidden", nil}] in ["1", "true"],
      do: Map.update!(acc, :hidden_rows, &(&1 + 1)),
      else: acc
  end

  defp sheet_field("col", attrs, acc) do
    val =
      Map.take(
        XLSXStructure.plain(attrs),
        ~w(min max width style hidden bestFit customWidth outlineLevel collapsed)
      )

    %{
      acc
      | columns: XLSXStructure.take(acc.columns, val, 1024),
        hidden_column_ranges:
          acc.hidden_column_ranges + if(attrs[{"hidden", nil}] in ["1", "true"], do: 1, else: 0)
    }
  end

  defp sheet_field("dimension", attrs, acc), do: %{acc | dimension: attrs[{"ref", nil}]}

  defp sheet_field("sheetView", attrs, acc),
    do: %{acc | views: XLSXStructure.take(acc.views, XLSXStructure.plain(attrs), 64)}

  defp sheet_field("pane", attrs, acc),
    do: put_in(acc, [:settings, "pane"], XLSXStructure.plain(attrs))

  defp sheet_field("mergeCell", attrs, acc),
    do: %{acc | merges: XLSXStructure.take(acc.merges, attrs[{"ref", nil}], 2048)}

  defp sheet_field("dataValidation", attrs, acc) do
    value =
      Map.take(
        XLSXStructure.plain(attrs),
        ~w(type operator allowBlank showDropDown showInputMessage showErrorMessage errorStyle sqref)
      )

    %{acc | validations: XLSXStructure.take(acc.validations, value, 1024)}
  end

  defp sheet_field("conditionalFormatting", attrs, acc),
    do: %{
      acc
      | conditional_formats:
          XLSXStructure.take(
            acc.conditional_formats,
            Map.take(XLSXStructure.plain(attrs), ~w(sqref pivot)),
            1024
          )
    }

  defp sheet_field("hyperlink", attrs, acc) do
    value = %{
      ref: attrs[{"ref", nil}],
      relationship_id: XLSXStructure.relationship_id(attrs),
      location_present: is_binary(attrs[{"location", nil}])
    }

    %{acc | hyperlinks: XLSXStructure.take(acc.hyperlinks, value, 1024)}
  end

  defp sheet_field(name, attrs, acc) when name in @settings do
    values = XLSXStructure.plain(attrs)
    values = if name == "sheetProtection", do: Map.take(values, @protection), else: values
    put_in(acc, [:settings, name], values)
  end

  defp sheet_field(_, _, acc), do: acc

  defp histogram(map, key) when is_binary(key) and byte_size(key) <= 64 do
    if map_size(map) < 2048 or Map.has_key?(map, key),
      do: Map.update(map, key, 1, &(&1 + 1)),
      else: map
  end

  defp histogram(map, _), do: map

  defp bounds(previous, ref) when is_binary(ref) and byte_size(ref) <= 16 do
    case Regex.run(~r/^([A-Z]{1,3})([1-9][0-9]{0,6})$/, ref) do
      [_, col, row] ->
        column = col |> :binary.bin_to_list() |> Enum.reduce(0, fn c, n -> n * 26 + c - 64 end)
        row = String.to_integer(row)

        if column <= 16_384 and row <= 1_048_576,
          do: extend(previous, column, row),
          else: previous

      _ ->
        previous
    end
  end

  defp bounds(previous, _), do: previous
  defp extend(nil, col, row), do: %{min_column: col, max_column: col, min_row: row, max_row: row}

  defp extend(prev, col, row),
    do: %{
      min_column: min(prev.min_column, col),
      max_column: max(prev.max_column, col),
      min_row: min(prev.min_row, row),
      max_row: max(prev.max_row, row)
    }

  defp related_parts(zip, rels) do
    Enum.reduce(["table", "drawing", "pivotTable", "comments"], {%{}, zip}, fn kind,
                                                                               {acc, state} ->
      candidates =
        Enum.filter(rels, &(&1.present and OPC.relationship_type?(&1.type, kind)))
        |> Enum.take(128)

      {parts, state} = Enum.map_reduce(candidates, state, &related/2)
      {Map.put(acc, kind, parts), state}
    end)
  end

  defp related(rel, zip) do
    {value, zip} =
      OPC.xml(
        zip,
        rel.part,
        %{attributes: %{}, counts: %{}, chart_types: %{}},
        &descriptor_event/2
      )

    {rels, zip} = OPC.relationships(zip, rel.part)

    charts =
      Enum.filter(rels, &(&1.present and OPC.relationship_type?(&1.type, "chart")))
      |> Enum.take(128)

    {charts, zip} = Enum.map_reduce(charts, zip, &chart/2)
    {Map.merge(value, %{part: rel.part, relationships: rels, charts: charts}), zip}
  end

  defp chart(rel, zip) do
    {value, zip} =
      OPC.xml(
        zip,
        rel.part,
        %{attributes: %{}, counts: %{}, chart_types: %{}},
        &descriptor_event/2
      )

    {Map.put(value, :part, rel.part), zip}
  end

  defp descriptor_event({:start, [{name, ns}], attrs}, acc)
       when ns in @sheet and name in ["table", "pivotTableDefinition"] do
    %{
      acc
      | attributes:
          Map.take(
            XLSXStructure.plain(attrs),
            ~w(id name displayName ref tableType headerRowCount totalsRowCount totalsRowShown cacheId dataCaption grandTotalCaption rowGrandTotals colGrandTotals createdVersion updatedVersion minRefreshableVersion)
          )
    }
  end

  defp descriptor_event({:start, [{name, ns} | _], _}, acc)
       when ns in @sheet and
              name in [
                "tableColumn",
                "pivotField",
                "rowField",
                "colField",
                "dataField",
                "pageField",
                "comment"
              ],
       do: update_in(acc, [:counts, name], fn n -> (n || 0) + 1 end)

  defp descriptor_event({:start, [{name, ns} | _], _}, acc)
       when ns in @drawing and
              name in [
                "twoCellAnchor",
                "oneCellAnchor",
                "absoluteAnchor",
                "pic",
                "graphicFrame",
                "sp",
                "cxnSp",
                "grpSp"
              ],
       do: update_in(acc, [:counts, name], fn n -> (n || 0) + 1 end)

  defp descriptor_event({:start, [{name, ns} | _], _}, acc) when ns in @chart do
    if String.ends_with?(name, "Chart"),
      do: %{acc | chart_types: histogram(acc.chart_types, name)},
      else: chart_count(name, acc)
  end

  defp descriptor_event(_, acc), do: acc

  defp chart_count(name, acc) when name in ["ser", "catAx", "valAx", "dateAx", "serAx", "legend"],
    do: update_in(acc, [:counts, name], fn n -> (n || 0) + 1 end)

  defp chart_count(_, acc), do: acc
end
