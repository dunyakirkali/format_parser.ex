defmodule FormatParser.XLSXMetadataTest do
  use ExUnit.Case, async: true
  @ns "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
  @rel "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

  defp fixture, do: File.read!("priv/test-generated-metadata.xlsx")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp members do
    {:ok, files} = :zip.extract(fixture(), [:memory])
    files
  end

  defp pack(files) do
    {:ok, {_, binary}} = :zip.create(~c"test.zip", files, [:memory])
    binary
  end

  defp replace(files, name, fun) do
    Enum.map(files, fn
      {^name, data} -> {name, fun.(data)}
      pair -> pair
    end)
  end

  test "independent synthetic workbook metadata and sheets are ordered" do
    parsed = FormatParser.parse(fixture())
    assert parsed.format == :xlsx
    assert parsed.nature == :document
    m = parsed.intrinsics
    assert m.complete
    assert m.conformance == :transitional
    assert m.main_part == "xl/workbook.xml"
    assert m.properties.core.title == "Synthetic workbook"
    assert m.properties.core.creator == "Example Author"
    assert m.properties.extended.company == "Example Co"
    assert [%{name: "Example", value: 42}, %{name: "Approved", value: true}] = m.properties.custom
    assert m.sheet_count == 2

    assert [
             %{index: 1, name: "Summary", type: "worksheet", visibility: "visible"},
             %{index: 2, name: "Hidden", type: "worksheet", visibility: "hidden"}
           ] = m.sheets

    assert m.workbook.defined_name_count == 1
    assert m.workbook.defined_names == [%{"name" => "ExampleRange"}]
  end

  test "sheet counts, hidden rows, bounds, format IDs, tables, chart and protection" do
    m = metadata(fixture())
    [sheet, hidden] = m.sheets
    assert sheet.complete and hidden.complete
    assert sheet.structure.bounds == %{min_column: 1, max_column: 4, min_row: 1, max_row: 5}
    assert sheet.structure.dimension == "A1:D5"
    assert sheet.structure.counts.cells == 9
    assert sheet.structure.counts.rows == 4
    assert sheet.structure.counts.formulas == 1
    assert sheet.structure.counts.validations == 1
    assert sheet.structure.counts.conditional_rules == 1
    assert sheet.structure.cell_types == %{"n" => 3, "s" => 6}
    assert sheet.structure.merges == ["A4:B4"]
    assert sheet.structure.hidden_rows == 1
    assert sheet.structure.hidden_column_ranges == 1
    assert sheet.structure.settings["pane"]["topLeftCell"] == "B2"
    assert sheet.structure.settings["pageSetup"]["orientation"] == "landscape"
    assert sheet.structure.settings["sheetProtection"]["sheet"] == "1"
    refute Map.has_key?(sheet.structure.settings["sheetProtection"], "password")

    assert [
             %{
               attributes: %{"name" => "SampleTable", "ref" => "A1:B2"},
               counts: %{"tableColumn" => 2}
             }
           ] = sheet.related_parts["table"]

    assert [%{charts: [%{chart_types: %{"barChart" => 1}, counts: %{"ser" => 1}}]}] =
             sheet.related_parts["drawing"]

    assert m.styles.groups["cellXfs"] == %{declared_count: 3, observed_count: 3}
    assert [%{id: 164, format_code: "0.0000"}] = m.styles.num_formats
    assert Enum.at(m.styles.cell_formats, 1)["numFmtId"] == "164"

    assert m.shared_strings == %{
             declared_count: 9,
             declared_unique_count: 7,
             observed_unique_count: 7
           }

    assert m.external_relationship_count == 1

    assert [%{mode: "External", part: nil, present: false, target: "https://example.invalid/"}] =
             Enum.filter(sheet.relationships, &(&1.mode == "External"))

    output = inspect(m, limit: :infinity)
    refute output =~ "CELL SECRET"
    refute output =~ "HIDDEN SECRET"
    refute output =~ "MERGED SECRET"
    refute output =~ "123456"
    refute output =~ "Summary!$A$2"
  end

  test "pivot cache, table and external link descriptors do not expose cell source formulas or credentials" do
    files =
      members()
      |> replace(~c"xl/workbook.xml", fn d ->
        String.replace(
          d,
          "</workbook>",
          "<pivotCaches><pivotCache cacheId=\"1\" r:id=\"rId99\"/></pivotCaches></workbook>"
        )
      end)
      |> replace(~c"xl/_rels/workbook.xml.rels", fn d ->
        String.replace(
          d,
          "</Relationships>",
          "<Relationship Id=\"rId99\" Type=\"#{@rel}/pivotCacheDefinition\" Target=\"pivotCache/pivotCacheDefinition1.xml\"/><Relationship Id=\"rId98\" Type=\"#{@rel}/connections\" Target=\"connections.xml\"/></Relationships>"
        )
      end)
      |> replace(~c"xl/worksheets/_rels/sheet1.xml.rels", fn d ->
        String.replace(
          d,
          "</Relationships>",
          "<Relationship Id=\"rId99\" Type=\"#{@rel}/pivotTable\" Target=\"../pivotTables/pivotTable1.xml\"/></Relationships>"
        )
      end)

    extra = [
      {~c"xl/pivotCache/pivotCacheDefinition1.xml",
       "<pivotCacheDefinition xmlns=\"#{@ns}\" recordCount=\"7\"><cacheFields count=\"1\"><cacheField name=\"SECRET COLUMN\"/></cacheFields></pivotCacheDefinition>"},
      {~c"xl/pivotTables/pivotTable1.xml",
       "<pivotTableDefinition xmlns=\"#{@ns}\" name=\"PivotExample\" cacheId=\"1\"><pivotFields count=\"1\"><pivotField/></pivotFields></pivotTableDefinition>"},
      {~c"xl/connections.xml",
       "<connections xmlns=\"#{@ns}\"><connection id=\"1\"><dbPr connection=\"SECRET CONNECTION\" command=\"SECRET QUERY\"/></connection></connections>"}
    ]

    m = metadata(pack(files ++ extra))
    assert [%{cache_id: 1, relationship_id: "rId99"}] = m.workbook.pivot_caches

    assert [%{attributes: %{"recordCount" => "7"}, counts: %{"cacheField" => 1}}] =
             m.related_parts["pivotCacheDefinition"]

    assert [%{counts: %{"connection" => 1}}] = m.related_parts["connections"]

    assert [%{attributes: %{"name" => "PivotExample"}, counts: %{"pivotField" => 1}}] =
             hd(m.sheets).related_parts["pivotTable"]

    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET COLUMN"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET CONNECTION"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET QUERY"
  end

  test "strict namespace, UTF16 and relocated workbook are supported" do
    files =
      members()
      |> replace(
        ~c"xl/workbook.xml",
        &String.replace(&1, @ns, "http://purl.oclc.org/ooxml/spreadsheetml/main")
      )
      |> replace(~c"docProps/core.xml", fn data ->
        <<0xFF, 0xFE>> <> :unicode.characters_to_binary(data, :utf8, {:utf16, :little})
      end)

    m = metadata(pack(files))
    assert m.conformance == :strict
    assert m.properties.core.title == "Synthetic workbook"

    files =
      members()
      |> replace(~c"_rels/.rels", &String.replace(&1, "xl/workbook.xml", "xl/renamed.xml"))
      |> replace(
        ~c"[Content_Types].xml",
        &String.replace(&1, "/xl/workbook.xml", "/xl/renamed.xml")
      )
      |> Enum.map(fn
        {~c"xl/workbook.xml", data} -> {~c"xl/renamed.xml", data}
        {~c"xl/_rels/workbook.xml.rels", data} -> {~c"xl/_rels/renamed.xml.rels", data}
        entry -> entry
      end)

    m = metadata(pack(files))
    assert m.main_part == "xl/renamed.xml"
    assert m.sheet_count == 2
    assert m.complete
  end

  test "malformed and oversized worksheets do not discard verified workbook metadata" do
    for {body, warning} <- [
          {"<!DOCTYPE worksheet [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><worksheet>&x;</worksheet>",
           :incomplete_xml},
          {"<worksheet xmlns=\"#{@ns}\"><sheetData>", :incomplete_xml},
          {:binary.copy("a", 9 * 1024 * 1024), :zip_part_limit}
        ] do
      file = members() |> replace(~c"xl/worksheets/sheet1.xml", fn _ -> body end) |> pack()
      m = metadata(file)
      refute m.complete
      refute hd(m.sheets).complete
      assert {"xl/worksheets/sheet1.xml", warning} in m.warnings
      assert m.properties.core.title == "Synthetic workbook"
      assert List.last(m.sheets).complete
      refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "file:///etc/passwd"
    end
  end

  test "missing and unsafe sheet targets remain inert, ordinary ZIP not falsely recognized" do
    file =
      members()
      |> replace(
        ~c"xl/_rels/workbook.xml.rels",
        &String.replace(&1, "worksheets/sheet1.xml", "../../outside.xml")
      )
      |> pack()

    m = metadata(file)
    refute m.complete
    assert %{part: nil, type: "worksheet", complete: false} = hd(m.sheets)
    assert FormatParser.parse(pack([{~c"note.txt", "xl/workbook.xml"}])).format == :zip
    truncated = binary_part(fixture(), 0, byte_size(fixture()) - 22)
    refute FormatParser.parse(truncated).intrinsics[:complete]
  end
end
