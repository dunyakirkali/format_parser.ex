defmodule FormatParser.ODSMetadataTest do
  use ExUnit.Case, async: true
  @office "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
  @mime "application/vnd.oasis.opendocument.spreadsheet"

  defp fixture, do: File.read!("priv/test-generated-metadata.ods")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp members do
    {:ok, files} = :zip.extract(fixture(), [:memory])
    files
  end

  defp pack(files) do
    {:ok, {_, binary}} =
      :zip.create(~c"test.ods", files, [:memory, {:uncompress, [~c"mimetype"]}])

    binary
  end

  defp replace(files, name, fun) do
    Enum.map(files, fn
      {^name, data} -> {name, fun.(data)}
      pair -> pair
    end)
  end

  test "independent ODS fixture has ordered visible and hidden sheets, root properties and styles/settings" do
    parsed = FormatParser.parse(fixture())
    assert parsed.format == :ods and parsed.nature == :document
    m = parsed.intrinsics
    assert m.complete and m.package.mimetype_conformant
    assert m.version == "1.2"
    assert m.mimetype == @mime
    assert m.properties.properties.title == "Synthetic ODS"
    assert m.properties.properties.creator == "Example Author"
    assert m.properties.properties.created.utc == ~U[2026-01-02 03:04:05Z]
    assert [%{name: "Approved", value: true}] = m.properties.custom
    assert m.properties.statistics["cell-count"] == 5010
    assert m.sheet_count == 2 and m.hidden_sheet_count == 1

    assert [
             %{index: 1, name: "Summary", hidden: false},
             %{index: 2, name: "Hidden sheet", hidden: true, protected: true}
           ] = m.sheets

    assert m.automatic_styles.table_visibility == %{"Visible" => false, "Hidden" => true}
    assert m.settings.values["ZoomValue"].value == 120
  end

  test "logical repeat counts, dimensions, merged and typed bounds without actual values or formulas" do
    m = metadata(fixture())
    [sheet, _] = m.sheets
    assert sheet.counts.row_elements == 3
    assert sheet.counts.column_elements == 1
    assert sheet.dimensions.rows == 1002
    assert sheet.dimensions.columns == 5
    assert sheet.dimensions.represented_cells == 5007

    assert sheet.dimensions.occupied_bounds == %{
             min_row: 1,
             max_row: 2,
             min_column: 1,
             max_column: 3
           }

    assert sheet.logical_counts.hidden_rows == 1000
    assert sheet.logical_counts.formula_cells == 1
    assert sheet.logical_counts.typed_cells == 4
    assert sheet.logical_counts.validated_cells == 1
    assert sheet.logical_counts.covered_cells == 1
    assert sheet.value_types == %{"float" => 2, "string" => 2}
    assert sheet.style_usage["ExampleCell"] == 1
    assert [%{start_row: 2, start_column: 1, column_span: 2, row_span: 1}] = sheet.merges
    assert [%{name: "ExampleAnnotation"}] = sheet.annotations

    assert [%{href: "https://example.invalid/", external: true, present: false}] =
             sheet.references

    assert m.workbook.named_range_count == 2

    assert [
             %{name: "ExampleRange", range: "Summary.A1:Summary.C2"},
             %{name: "ExampleExpression", kind: "named-expression", range: nil}
           ] = m.workbook.named_ranges

    assert [%{"name" => "ExampleValidation"}] = m.workbook.validations
    output = inspect(m, limit: :infinity, printable_limit: :infinity)

    for secret <- [
          "CELL SECRET",
          "MERGED SECRET",
          "HIDDEN SECRET",
          "LINK SECRET",
          "COMMENT SECRET",
          "COMMENT AUTHOR",
          "123456",
          "cell-content-is-whole-number"
        ] do
      refute output =~ secret
    end
  end

  test "extreme repeats are arithmetic, clipped or invalid repeats warn, no expansion" do
    file =
      members()
      |> replace(~c"content.xml", fn d ->
        String.replace(
          d,
          ~s(table:number-rows-repeated="1000"),
          ~s(table:number-rows-repeated="1000000000000")
        )
        |> String.replace(
          ~s(table:number-columns-repeated="5"),
          ~s(table:number-columns-repeated="1000000000000")
        )
      end)
      |> pack()

    m = metadata(file)
    sheet = hd(m.sheets)
    assert sheet.dimensions.rows == 1_000_000_000_002
    assert sheet.dimensions.columns == 1_000_000_000_000
    assert sheet.dimensions.represented_cells == 1_000_000_000_000_000_000_000_007
    assert length(sheet.row_descriptors) == 3
    assert sheet.invalid_repeats == 0

    file =
      members()
      |> replace(~c"content.xml", fn d ->
        String.replace(
          d,
          ~s(table:number-rows-repeated="1000"),
          ~s(table:number-rows-repeated="999999999999999999")
        )
        |> String.replace(
          ~s(table:number-columns-repeated="5"),
          ~s(table:number-columns-repeated="0")
        )
      end)
      |> pack()

    m = metadata(file)
    refute m.complete
    assert :invalid_or_clipped_sheet_repeats in m.warnings
    assert hd(m.sheets).dimensions.rows == 1_000_000_000_002
    assert hd(m.sheets).invalid_repeats > 0
  end

  test "embedded chart directory, pivot and database descriptors; nested metadata remains isolated" do
    files =
      members()
      |> replace(~c"content.xml", fn data ->
        data
        |> String.replace(
          "</office:spreadsheet>",
          "<table:database-ranges><table:database-range table:name=\"ExampleDB\" table:target-range-address=\"Summary.A1:Summary.C2\"><table:database-source-sql table:sql-statement=\"SECRET SQL\"/></table:database-range></table:database-ranges><table:data-pilot-tables><table:data-pilot-table table:name=\"PivotExample\" table:target-range-address=\"Summary.F1\"><table:source-cell-range table:cell-range-address=\"Summary.A1:Summary.C2\"/><table:data-pilot-field table:source-field-name=\"SECRET FIELD\" table:orientation=\"row\"/></table:data-pilot-table></table:data-pilot-tables></office:spreadsheet>"
        )
        |> String.replace(
          "</table:table-row>",
          "<table:table-cell><draw:frame xmlns:draw=\"urn:oasis:names:tc:opendocument:xmlns:drawing:1.0\"><draw:object xlink:href=\"./Object 1\" xmlns:xlink=\"http://www.w3.org/1999/xlink\"/></draw:frame></table:table-cell></table:table-row>",
          global: false
        )
      end)
      |> replace(
        ~c"META-INF/manifest.xml",
        &String.replace(
          &1,
          "</manifest:manifest>",
          "<manifest:file-entry manifest:full-path=\"Object 1/\" manifest:media-type=\"application/vnd.oasis.opendocument.chart\"/><manifest:file-entry manifest:full-path=\"Object 1/meta.xml\" manifest:media-type=\"text/xml\"/></manifest:manifest>"
        )
      )

    m =
      metadata(
        pack(
          files ++
            [
              {~c"Object 1/meta.xml",
               "<office:document-meta xmlns:office=\"#{@office}\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\"><office:meta><dc:title>NESTED SECRET</dc:title></office:meta></office:document-meta>"}
            ]
        )
      )

    assert m.properties.properties.title == "Synthetic ODS"
    assert Enum.any?(m.package.inventory.embedded_parts, &(&1.path == "Object 1/" and &1.present))

    assert Enum.any?(
             hd(m.sheets).references,
             &(&1.kind == "object" and &1.directory and &1.present)
           )

    assert [%{"name" => "ExampleDB", "target-range-address" => "Summary.A1:Summary.C2"}] =
             m.workbook.database_ranges

    assert m.workbook.counts["database-source-sql"] == 1

    assert [
             %{
               attributes: %{"name" => "PivotExample"},
               fields: %{"row" => 1},
               source_kind: "source-cell-range",
               source_range: "Summary.A1:Summary.C2"
             }
           ] = m.workbook.pivots

    output = inspect(m, limit: :infinity, printable_limit: :infinity)
    for secret <- ["NESTED SECRET", "SECRET SQL", "SECRET FIELD"], do: refute(output =~ secret)
  end

  test "encryption and signature/macros indicate protection, no content decryption" do
    files =
      members()
      |> replace(~c"META-INF/manifest.xml", fn data ->
        String.replace(
          data,
          ~s(<manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/>),
          ~s(<manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"><manifest:encryption-data manifest:checksum-type="SHA1" manifest:checksum="SECRET CHECKSUM"><manifest:algorithm manifest:algorithm-name="aes256" manifest:initialisation-vector="SECRET IV"/></manifest:encryption-data></manifest:file-entry>)
        )
      end)

    signed =
      "<ds:Signature xmlns:ds=\"http://www.w3.org/2000/09/xmldsig#\"><ds:SignatureValue>SIGNATURE SECRET</ds:SignatureValue></ds:Signature>"

    m =
      metadata(
        pack(
          files ++
            [
              {~c"Basic/script.xml", "SCRIPT SECRET"},
              {~c"META-INF/documentsignatures.xml", signed}
            ]
        )
      )

    assert m.security.encrypted and m.security.macros_present and m.security.signatures_present
    assert [%{path: "content.xml"}] = m.security.encrypted_resources
    assert {"content.xml", :encrypted_odf_part} in m.warnings
    assert m.sheet_count == 0
    assert m.properties.properties.title == "Synthetic ODS"
    refute m.complete
    output = inspect(m, limit: :infinity, printable_limit: :infinity)

    for secret <- ["SECRET CHECKSUM", "SECRET IV", "SCRIPT SECRET", "SIGNATURE SECRET"],
        do: refute(output =~ secret)
  end

  test "malformed XML, DTD and oversized content, unsafe links, exact MIME/truncation" do
    for {body, warning} <- [
          {"<!DOCTYPE document-content [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><document-content>&x;</document-content>",
           :incomplete_xml},
          {"<office:document-content xmlns:office=\"#{@office}\"><office:body>", :incomplete_xml},
          {:binary.copy("a", 9 * 1024 * 1024), :zip_part_limit}
        ] do
      m = metadata(members() |> replace(~c"content.xml", fn _ -> body end) |> pack())
      refute m.complete
      assert {"content.xml", warning} in m.warnings
      assert m.properties.properties.title == "Synthetic ODS"
      refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "file:///etc/passwd"
    end

    m =
      metadata(
        members()
        |> replace(
          ~c"content.xml",
          &String.replace(&1, "https://example.invalid/", "../../outside.xml")
        )
        |> pack()
      )

    assert [%{part: nil, present: false}] = hd(m.sheets).references
    assert FormatParser.parse(pack([{~c"note.txt", @mime}])).format == :zip
    assert FormatParser.parse(pack([{~c"mimetype", @mime <> " "}])).format == :zip
    truncated = binary_part(fixture(), 0, byte_size(fixture()) - 22)
    assert FormatParser.parse(truncated).format == :ods
    refute metadata(truncated).complete
  end

  test "ODF 1.3 and UTF16 root metadata" do
    files =
      members()
      |> Enum.map(fn
        {name, data}
        when name in [~c"meta.xml", ~c"content.xml", ~c"styles.xml", ~c"settings.xml"] ->
          {name, String.replace(data, ~s(office:version="1.2"), ~s(office:version="1.3"))}

        entry ->
          entry
      end)
      |> replace(~c"meta.xml", fn data ->
        <<0xFF, 0xFE>> <> :unicode.characters_to_binary(data, :utf8, {:utf16, :little})
      end)

    m = metadata(pack(files))
    assert m.version == "1.3"
    assert m.properties.version == "1.3"
    assert m.sheet_count == 2
    assert Enum.all?(m.warnings, &match?({"mimetype", :nonconformant_odf_mimetype}, &1))
  end

  test "repeated formula cells are counted arithmetically and sheet visibility can inherit a style" do
    files =
      members()
      |> replace(~c"content.xml", fn data ->
        data
        |> String.replace(
          ~s(table:formula="of:=123456+1"),
          ~s(table:formula="of:=123456+1" table:number-columns-repeated="3")
        )
        |> String.replace(~s(table:style-name="Hidden"), ~s(table:style-name="InheritedHidden"))
        |> String.replace(
          "</office:automatic-styles>",
          "<style:style style:name=\"InheritedHidden\" style:family=\"table\" style:parent-style-name=\"Hidden\"/></office:automatic-styles>"
        )
      end)

    m = metadata(pack(files))
    assert hd(m.sheets).logical_counts.formula_cells == 3
    assert hd(m.sheets).counts.formula_elements == 1
    assert List.last(m.sheets).hidden
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "123456"
  end
end
