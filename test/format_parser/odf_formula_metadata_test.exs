defmodule FormatParser.ODFFormulaMetadataTest do
  use ExUnit.Case, async: true
  @mime "application/vnd.oasis.opendocument.formula"
  @math "http://www.w3.org/1998/Math/MathML"

  defp fixture, do: File.read!("priv/test-generated-metadata.odf")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp members do
    {:ok, files} = :zip.extract(fixture(), [:memory])
    files
  end

  defp pack(files) do
    {:ok, {_, binary}} =
      :zip.create(~c"test.odf", files, [:memory, {:uncompress, [~c"mimetype"]}])

    binary
  end

  defp replace(files, name, fun) do
    Enum.map(files, fn
      {^name, data} -> {name, fun.(data)}
      pair -> pair
    end)
  end

  defp formula(body) do
    members()
    |> replace(~c"content.xml", fn _ -> body end)
    |> pack()
    |> metadata()
  end

  test "independent native MathML-root ODF fixture through public parser" do
    parsed = FormatParser.parse(fixture())
    assert parsed.format == :odf and parsed.nature == :document
    m = parsed.intrinsics
    assert m.complete and m.package.mimetype_conformant
    assert m.mimetype == @mime and m.subtype == :formula and m.version == "1.2"
    assert m.properties.properties.title == "Synthetic ODF Formula"
    assert [%{name: "Approved", value: true}] = m.properties.custom
    assert m.settings.values["ViewAreaWidth"].value == 1200
    assert m.formula_count == 1
    assert m.formula.present and m.formula.display == "block"
    assert m.formula.markup_type == :presentation
    assert m.formula.element_count == 21
    assert m.formula.token_count == 8 and m.formula.operator_count == 1
    assert m.formula.element_counts["mfrac"] == 1
    assert m.formula.element_counts["msqrt"] == 1
    assert m.formula.annotation_encodings == %{"StarMath 5.0" => 1}

    assert [%{kind: "mtable", row_count: 2, cell_count: 4, maximum_declared_columns: 2}] =
             m.formula.tables

    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "1 over x"
  end

  test "prefixed MathML, content operators, matrices and piecewise counts" do
    m =
      formula("""
      <m:math xmlns:m="#{@math}" m:mode="inline">
        <m:apply><m:plus/><m:ci>SECRET VARIABLE</m:ci><m:cn>123456</m:cn></m:apply>
        <m:matrix><m:matrixrow><m:cn>1</m:cn><m:matrix><m:matrixrow><m:cn>2</m:cn></m:matrixrow></m:matrix></m:matrixrow></m:matrix>
        <m:piecewise><m:piece><m:cn>1</m:cn><m:apply><m:lt/><m:ci>x</m:ci><m:cn>0</m:cn></m:apply></m:piece><m:otherwise><m:cn>0</m:cn></m:otherwise></m:piecewise>
      </m:math>
      """)

    assert m.formula.display == "inline"
    assert m.formula.markup_type == :content
    assert m.formula.operator_count == 2

    assert [
             %{kind: "matrix", row_count: 1, cell_count: 2},
             %{kind: "matrix", cell_count: 1},
             %{kind: "piecewise", row_count: 2, otherwise_count: 1, cell_count: 3}
           ] = m.formula.tables

    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET VARIABLE"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "123456"
  end

  test "annotation subtrees and foreign namespace impostors are excluded; links counted not exposed" do
    m =
      formula("""
      <math xmlns="#{@math}" xmlns:f="urn:foreign" xmlns:xlink="http://www.w3.org/1999/xlink">
        <semantics><mrow>
          <mi xlink:href="https://example.invalid/SECRET">HIDDEN TOKEN</mi>
          <f:mo><mo>HIDDEN OPERATOR</mo></f:mo>
          <apply><csymbol definitionURL="https://example.invalid/SECRET">HIDDEN SYMBOL</csymbol></apply>
          <unknown_key_that_is_not_retained/>
        </mrow><annotation encoding="SECRET ENCODING">HIDDEN ANNOTATION</annotation>
        <annotation-xml encoding="MathML-Content"><math><matrix><matrixrow><cn>42</cn></matrixrow></matrix></math></annotation-xml>
        </semantics>
      </math>
      """)

    assert m.formula.markup_type == :mixed
    assert m.formula_count == 1
    assert m.formula.annotation_count == 2
    assert m.formula.annotation_encodings == %{"other_or_unspecified" => 1, "MathML-Content" => 1}
    assert m.formula.link_count == 2
    assert m.formula.table_count == 0
    assert m.formula.operator_count == 0
    assert m.formula.element_counts["unknown"] == 1

    for secret <- ["SECRET", "HIDDEN", "unknown_key_that_is_not_retained", "example.invalid"] do
      refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ secret
    end
  end

  test "labeled rows, spans, nested tables and descriptor limits without grid expansion" do
    m =
      formula("""
      <math xmlns="#{@math}"><mtable><mlabeledtr><mtd><mtext>label</mtext></mtd>
      <mtd columnspan="1000000000000" rowspan="0"><mtable><mtr><mtd/></mtr></mtable></mtd>
      <mtd/></mlabeledtr><mtr><mtd/></mtr></mtable></math>
      """)

    assert [
             %{
               row_count: 2,
               labeled_row_count: 1,
               cell_count: 3,
               maximum_declared_columns: 1_000_001,
               span_cell_count: 1
             },
             %{row_count: 1, cell_count: 1}
           ] = m.formula.tables

    assert m.formula.invalid_spans == 2
    assert :invalid_or_clipped_math_spans in m.warnings

    m = formula("<math xmlns=\"#{@math}\">" <> String.duplicate("<mtable/>", 513) <> "</math>")
    assert m.formula.table_count == 513 and length(m.formula.tables) == 512
    assert :formula_table_limit in m.warnings
  end

  test "embedded formulas and metadata do not change root; encrypted roots are not read" do
    additions = [
      {~c"Object 1/content.xml", "<math xmlns=\"#{@math}\"><matrix/></math>"},
      {~c"Object 1/meta.xml", "EMBEDDED SECRET"},
      {~c"Basic/secret.xml", "SCRIPT SECRET"},
      {~c"META-INF/documentsignatures.xml",
       "<Signature xmlns=\"http://www.w3.org/2000/09/xmldsig#\">SIGNATURE SECRET</Signature>"}
    ]

    files = members() ++ additions
    m = metadata(pack(files))
    assert m.formula_count == 1 and m.formula.table_count == 1
    assert m.properties.properties.title == "Synthetic ODF Formula"
    assert m.security.macros_present and m.security.signatures_present
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET"

    encrypted =
      files
      |> replace(~c"META-INF/manifest.xml", fn xml ->
        String.replace(
          xml,
          ~s(<manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/>),
          ~s(<manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"><manifest:encryption-data manifest:checksum="CHECKSUM SECRET"><manifest:algorithm manifest:algorithm-name="example"/></manifest:encryption-data></manifest:file-entry>)
        )
      end)
      |> pack()
      |> metadata()

    assert encrypted.security.encrypted
    assert encrypted.formula_count == 0
    assert {"content.xml", :encrypted_odf_part} in encrypted.warnings
    refute inspect(encrypted, limit: :infinity, printable_limit: :infinity) =~ "CHECKSUM SECRET"
  end

  test "DTD, invalid root, truncation, deep and oversized MathML stay bounded" do
    for {body, warning} <- [
          {"<!DOCTYPE math [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><math xmlns=\"#{@math}\">&x;</math>",
           {"content.xml", :incomplete_xml}},
          {"<math xmlns=\"urn:foreign\"/>", :invalid_odf_formula_root},
          {"<math xmlns=\"#{@math}\"><mrow>", {"content.xml", :incomplete_xml}},
          {"<math xmlns=\"#{@math}\">" <>
             String.duplicate("<mrow>", 70) <> String.duplicate("</mrow>", 70) <> "</math>",
           {"content.xml", :incomplete_xml}},
          {:binary.copy("a", 9 * 1024 * 1024), {"content.xml", :zip_part_limit}}
        ] do
      m = formula(body)
      refute m.complete
      assert warning in m.warnings
      assert m.properties.properties.title == "Synthetic ODF Formula"
      refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "file:///etc/passwd"
    end
  end

  test "allowlisted formula layout options but not printer or arbitrary settings" do
    files =
      members()
      |> replace(~c"settings.xml", fn xml ->
        String.replace(xml, "</config:config-item-set>", """
        <config:config-item config:name="BaseFontHeight" config:type="short">12</config:config-item>
        <config:config-item config:name="IsTextMode" config:type="boolean">true</config:config-item>
        <config:config-item config:name="FontNameMath" config:type="string">SECRET FONT</config:config-item>
        <config:config-item config:name="PrinterSetup" config:type="base64Binary">SECRET PRINTER</config:config-item>
        </config:config-item-set>
        """)
      end)

    m = metadata(pack(files))
    assert m.settings.values["BaseFontHeight"].value == 12
    assert m.settings.values["IsTextMode"].value == true
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET"
  end

  test "formula-template MIME, UTF16, older mode and generic ODF subtype routing" do
    files =
      members()
      |> replace(~c"mimetype", &(&1 <> "-template"))
      |> replace(~c"META-INF/manifest.xml", &String.replace(&1, @mime, @mime <> "-template"))
      |> replace(~c"content.xml", fn _ ->
        <<0xFF, 0xFE>> <>
          :unicode.characters_to_binary(
            ~s(<math xmlns="#{@math}" mode="display"><mn>1</mn></math>),
            :utf8,
            {:utf16, :little}
          )
      end)

    m = metadata(pack(files))
    assert m.mimetype == @mime <> "-template" and m.formula.display == "block"
    assert m.formula_count == 1

    assert FormatParser.parse(
             pack([{~c"mimetype", "application/vnd.oasis.opendocument.graphics"}])
           ).format == :odf

    assert FormatParser.parse(pack([{~c"mimetype", @mime <> "x"}])).format == :zip
    truncated = binary_part(fixture(), 0, byte_size(fixture()) - 22)
    assert FormatParser.parse(truncated).format == :odf
    refute metadata(truncated).complete
  end
end
