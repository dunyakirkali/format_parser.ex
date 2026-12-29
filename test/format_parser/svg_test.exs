defmodule FormatParser.SVGTest do
  use ExUnit.Case, async: true

  test "existing SVG extracts fractional dimensions, viewBox and vector structure" do
    image = FormatParser.parse(File.read!("priv/test.svg"))
    assert %{format: :svg, nature: :image, width_px: 658, height_px: 524} = image
    i = image.intrinsics
    assert i.complete
    assert i.declared_version == "1.1"
    assert i.geometry.width.css_px == 657.8592940902163
    assert i.geometry.view_box.width == 328.92964704510814
    assert i.svg_element_counts["path"] == 1
    assert i.svg_element_counts["g"] == 2
    assert [%{kind: :embedded_data, attribute: "style-text"}] = i.references
    assert i.metadata_xml == ["<metadata></metadata>"]
  end

  test "absolute CSS units and scientific notation give fixed intrinsic dimensions" do
    for {w, h, expected} <- [
          {"1in", "2.54cm", {96, 96}},
          {"25.4mm", "101.6Q", {96, 96}},
          {"72pt", "6pc", {96, 96}},
          {".5in", "1.e2", {48, 100}},
          {"1e2px", "+12.5", {100, 13}},
          {"0", "-1", {0, nil}}
        ] do
      img = FormatParser.parse(~s(<svg width="#{w}" height="#{h}"/>))
      assert {img.width_px, img.height_px} == expected
    end
  end

  test "relative and omitted dimensions are not mistaken for pixel dimensions" do
    i = FormatParser.parse(~s(<svg width="100%" height="2em" viewBox="-10, -5, 200, 100"/>))
    assert {i.width_px, i.height_px} == {nil, nil}
    assert i.intrinsics.geometry.aspect_ratio == 2.0
    assert i.intrinsics.geometry.width.unit == "%"
    assert i.intrinsics.geometry.view_box.min_x == -10.0

    image = FormatParser.parse(~s(<svg viewBox="0 0 640 480"/>))
    assert image.width_px == nil
    assert image.intrinsics.geometry.view_box.width == 640
    assert image.intrinsics.geometry.aspect_ratio == 640 / 480

    img = FormatParser.parse(~s(<svg width="10cm" viewBox="0 0 20 10"/>))
    assert img.width_px == 378
    assert img.height_px == nil
    assert img.intrinsics.geometry.aspect_ratio == 2

    assert FormatParser.parse(~s(<svg viewBox="0 0 -1 2"/>)).intrinsics.geometry.view_box == nil
    assert FormatParser.parse(~s(<svg width="1e9999"/>)).width_px == nil
  end

  test "simple inline sizing overrides presentation attributes including important declarations" do
    image =
      FormatParser.parse(
        ~s(<svg width="20" height="30" style="width: 2in !important; height: 50px; width: 10px"/>)
      )

    assert {image.width_px, image.height_px} == {192, 50}
    assert image.intrinsics.root_attributes["width"] == "20"
  end

  test "XML prolog, standalone namespace prefix, descriptions, metadata and references" do
    xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <?xml-stylesheet href="remote.css" type="text/css"?>
    <!-- leading comment -->
    <!DOCTYPE s:svg SYSTEM "https://example.invalid/svg.dtd">
    <s:svg xmlns:s="http://www.w3.org/2000/svg" xmlns:l="http://www.w3.org/1999/xlink"
           xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#" width="100" height="50">
      <s:title>Art &amp; science &#x2603;</s:title>
      <s:desc><![CDATA[<description> & raw]]></s:desc>
      <s:metadata><r:RDF><r:Description><dc:creator><r:Bag><r:li>Example</r:li></r:Bag></dc:creator><dc:date>2026-01-01</dc:date></r:Description></r:RDF></s:metadata>
      <s:g id="group" transform="translate(1 2)">
        <s:path id="p" d="M 0 0 L 10 5" fill="url(#gradient)" />
        <s:use l:href="#p" /><s:image href="https://example.invalid/never-fetch.png"/>
        <s:script href="danger.js"/><s:rect onclick="anything()"/>
        <s:foreignObject><p xmlns="http://www.w3.org/1999/xhtml">text</p><p xmlns="">none</p></s:foreignObject>
      </s:g>
    </s:svg>
    """

    i = FormatParser.parse(xml).intrinsics
    assert i.root_name == "s:svg"
    assert i.namespace == "http://www.w3.org/2000/svg"
    assert i.title == "Art & science ☃"
    assert i.description == "<description> & raw"
    assert i.metadata_fields["creator"] |> hd() |> Map.fetch!(:values) == ["Example"]
    assert i.metadata_fields["date"] |> hd() |> Map.fetch!(:values) == ["2026-01-01"]
    assert [metadata] = i.metadata_xml
    assert String.starts_with?(metadata, "<s:metadata>")
    assert String.ends_with?(metadata, "</s:metadata>")
    assert i.svg_element_counts["p"] == nil
    assert i.svg_element_counts["path"] == 1
    assert i.contains_script
    assert i.contains_foreign_object
    assert i.event_handler_attribute_count == 1

    assert Enum.map(i.references, &{&1.kind, &1.value}) ==
             [
               {:fragment, "#gradient"},
               {:fragment, "#p"},
               {:external_or_other, "https://example.invalid/never-fetch.png"},
               {:external_or_other, "danger.js"}
             ]

    assert i.complete
    assert :doctype_not_resolved in i.warnings
    assert Enum.map(i.prolog, & &1.kind) == [:pi, :pi, :comment, :doctype]
    path = Enum.find(i.elements, &(&1.local_name == "path"))
    group = Enum.find(i.elements, &(&1.attributes["id"] == "group"))
    assert group.index == 10
    assert path.index == 11
    assert path.parent == 10
    assert path.attributes["d"] == "M 0 0 L 10 5"
  end

  test "mixed text retains document order and malformed viewBox separators are rejected" do
    image = FormatParser.parse("<svg viewBox='0,,0,1,1'><title>A<tspan>B</tspan>C</title></svg>")
    assert image.intrinsics.title == "ABC"
    assert image.intrinsics.geometry.view_box == nil
    title = Enum.find(image.intrinsics.elements, &(&1.local_name == "title"))
    assert Enum.map(title.text_segments, & &1.value) == ["A", "C"]
  end

  test "custom and external entities are never expanded, even with internal subsets" do
    xml = """
    <!DOCTYPE svg [<!-- ]> --> <!ENTITY local SYSTEM "file:///etc/passwd"> <!ENTITY a "EXPANSION">]>
    <svg><title>&local; &a; &amp;a; &#65; &#x1F600; &#xD800;</title></svg>
    """

    i = FormatParser.parse(xml).intrinsics
    assert i.title == "&local; &a; &a; A 😀 &#xD800;"
    assert i.warnings == [:doctype_not_resolved]
    assert i.complete
  end

  test "UTF-8 BOM, UTF-16 endianness and declared Latin-1 encoding" do
    xml = "<svg width='10'><title>日本</title></svg>"

    for {encoding, bytes} <- [
          {:utf8_bom, <<0xEF, 0xBB, 0xBF>> <> xml},
          {:utf16be, <<0xFE, 0xFF>> <> :unicode.characters_to_binary(xml, :utf8, {:utf16, :big})},
          {:utf16le,
           <<0xFF, 0xFE>> <> :unicode.characters_to_binary(xml, :utf8, {:utf16, :little})}
        ] do
      image = FormatParser.parse(bytes)
      assert image.width_px == 10
      assert image.intrinsics.title == "日本"
      assert image.intrinsics.encoding == encoding
    end

    bytes =
      <<"<?xml version='1.0' encoding='ISO-8859-1'?><svg><title>caf", 233, "</title></svg>">>

    assert FormatParser.parse(bytes).intrinsics.title == "café"
  end

  test "SVGZ is identified only when its decompressed root is SVG" do
    svgz = :zlib.gzip("<svg width='10' height='20'/>")

    assert %{format: :svg, width_px: 10, height_px: 20, intrinsics: %{gzip: true}} =
             FormatParser.parse(svgz)

    assert %{format: :gz} = FormatParser.parse(:zlib.gzip("ordinary text"))
    assert %{format: :gz} = FormatParser.parse(binary_part(svgz, 0, byte_size(svgz) - 5))
    bomb = :zlib.gzip("<svg>" <> :binary.copy("a", 16 * 1024 * 1024) <> "</svg>")
    assert %{format: :gz} = FormatParser.parse(bomb)
  end

  test "rejects other XML and HTML roots, unbound prefixes and spoofed names" do
    for xml <- [
          "<svgfoo/>",
          "<svg xmlns='https://invalid.example'/>",
          "<x:svg/>",
          "<?xml version='1.0'?><html><svg/></html>",
          "<!-- <svg/> --><root/>"
        ] do
      assert FormatParser.parse(xml) == {:error, "Unknown"}
    end
  end

  test "truncated content and mismatched tags return partial metadata" do
    image = FormatParser.parse("<svg width='40'><title>Partial</title><path d='M 0 0'")
    assert image.width_px == 40
    refute image.intrinsics.complete
    assert :invalid_xml_token in image.intrinsics.warnings
    assert image.intrinsics.title == "Partial"
    i = FormatParser.parse("<svg><g></svg>").intrinsics
    refute i.complete
    assert :mismatched_close_tag in i.warnings

    for n <- 1..36 do
      sample = "<svg width='40'><title>Partial</title></svg>"
      result = FormatParser.parse(binary_part(sample, 0, n))
      assert match?(%FormatParser.Image{format: :svg}, result) or result == {:error, "Unknown"}
    end
  end

  test "element and nesting limits return bounded partial results" do
    i =
      FormatParser.parse(
        "<svg>" <> String.duplicate("<g>", 200) <> String.duplicate("</g>", 200) <> "</svg>"
      ).intrinsics

    assert :depth_limit in i.warnings
    assert i.element_count == 128
    refute i.complete
    i = FormatParser.parse("<svg>" <> String.duplicate("<rect/>", 10_001) <> "</svg>").intrinsics
    assert :element_limit in i.warnings
    assert i.element_count == 10_000
  end
end
