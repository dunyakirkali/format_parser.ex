defmodule FormatParser.PPTXMetadataTest do
  use ExUnit.Case, async: true
  @ns "http://schemas.openxmlformats.org/presentationml/2006/main"
  @rel "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

  defp fixture, do: File.read!("priv/test-generated-metadata.pptx")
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

  test "independent PPTX fixture uses actual slide list order and EMU sizes, not stale properties" do
    parsed = FormatParser.parse(fixture())
    assert parsed.format == :pptx
    assert parsed.nature == :document
    m = parsed.intrinsics
    assert m.complete
    assert m.conformance == :transitional
    assert m.properties.core.title == "Synthetic presentation"
    assert m.properties.core.creator == "Example Author"
    assert m.slide_count == 2
    assert m.hidden_slide_count == 1

    assert [
             %{id: 256, index: 1, hidden: false, complete: true},
             %{id: 257, index: 2, hidden: true, complete: true}
           ] = m.slides

    assert m.slide_size.width_emu == 11_887_200
    assert m.slide_size.height_emu == 6_858_000
    assert m.slide_size.width_points == 936.0
    assert m.slide_size.height_inches == 7.5
    assert m.notes_size.width_inches == 7.5
    assert m.notes_size.height_inches == 10.0
  end

  test "shape/notes/table/chart and hyperlink descriptors without document contents" do
    m = metadata(fixture())
    [slide, _hidden] = m.slides
    assert slide.structure.counts.shapes == 1
    assert slide.structure.counts.text_boxes == 1
    assert slide.structure.counts.graphic_frames == 2
    assert slide.structure.counts.pictures == 1
    assert slide.structure.counts.tables == 1
    assert slide.structure.counts.table_cells == 4
    assert slide.structure.counts.chart_references == 1

    assert slide.structure.hyperlinks == [
             %{kind: "hlinkClick", relationship_id: "rId2", action_present: false}
           ]

    assert [%{attributes: %{"spd" => "fast", "advTm" => "1500"}, effects: [%{type: "fade"}]}] =
             slide.structure.transitions

    assert [%{root: "notes", counts: %{shapes: 3}}] = slide.related_parts["notesSlide"]

    assert [%{root: "chartSpace", chart_types: %{"barChart" => 1}, counts: %{"ser" => 1}}] =
             slide.related_parts["chart"]

    assert [%{name: "Blank"}] = slide.related_parts["slideLayout"]

    assert [%{layouts: layouts, themes: [%{theme: %{"theme" => "Office Theme"}}]}] =
             m.related_parts["slideMaster"]

    assert length(layouts) == 11
    assert length(m.related_parts["notesMaster"]) == 1
    assert Enum.any?(m.package.media_parts, &(&1.content_type == "image/png"))
    assert [%{part: "ppt/embeddings/Microsoft_Excel_Sheet1.xlsx"}] = m.package.embedded_parts
    assert m.external_relationship_count == 1

    assert [%{part: nil, present: false, target: "https://example.invalid/"}] =
             Enum.filter(slide.relationships, &(&1.mode == "External"))

    output = inspect(m, limit: :infinity, printable_limit: :infinity)
    refute output =~ "SLIDE SECRET"
    refute output =~ "TABLE SECRET"
    refute output =~ "CHART SECRET"
    refute output =~ "CHART CATEGORY"
    refute output =~ "NOTES SECRET"
    refute output =~ "HIDDEN SECRET"
  end

  test "custom show, sections, timing and comments expose descriptors, not instructions" do
    files =
      members()
      |> replace(~c"ppt/presentation.xml", fn d ->
        # Extension content is illustrative; no schema/conformance claim.
        String.replace(
          d,
          "</p:presentation>",
          "<p:custShowLst><p:custShow name=\"Example Show\" id=\"1\"><p:sldLst><p:sld r:id=\"rId9\"/></p:sldLst></p:custShow></p:custShowLst><p:modifyVerifier hashValue=\"SECRET HASH\"/><p:extLst><p:ext uri=\"{example}\"><p14:sectionLst xmlns:p14=\"http://schemas.microsoft.com/office/powerpoint/2010/main\"><p14:section name=\"Example Section\" id=\"{section}\"><p14:sldIdLst><p14:sldId id=\"256\"/></p14:sldIdLst></p14:section></p14:sectionLst></p:ext></p:extLst></p:presentation>"
        )
      end)
      |> replace(~c"ppt/slides/slide1.xml", fn d ->
        String.replace(
          d,
          "</p:sld>",
          "<p:timing><p:tnLst><p:par><p:cTn id=\"1\" dur=\"1000\" nodeType=\"tmRoot\"><p:childTnLst><p:anim><p:cBhvr><p:cTn id=\"2\" dur=\"500\"/></p:cBhvr></p:anim><p:cmd cmd=\"SECRET COMMAND\"/></p:childTnLst></p:cTn></p:par></p:tnLst></p:timing></p:sld>"
        )
      end)
      |> replace(~c"ppt/slides/_rels/slide1.xml.rels", fn d ->
        String.replace(
          d,
          "</Relationships>",
          "<Relationship Id=\"rId99\" Type=\"#{@rel}/comments\" Target=\"../comments/comment1.xml\"/></Relationships>"
        )
      end)

    m =
      metadata(
        pack(
          files ++
            [
              {~c"ppt/comments/comment1.xml",
               "<p:cmLst xmlns:p=\"#{@ns}\"><p:cm authorId=\"1\" idx=\"1\"><p:text>SECRET COMMENT</p:text></p:cm></p:cmLst>"}
            ]
        )
      )

    assert m.presentation.protection_present

    assert [%{name: "Example Show", slide_relationship_ids: ["rId9"]}] =
             m.presentation.custom_shows

    assert [%{name: "Example Section", slide_ids: [256]}] = m.presentation.sections
    assert hd(m.slides).structure.counts.animations == 1
    assert hd(m.slides).structure.counts.command_nodes == 1

    assert [%{"id" => "1", "dur" => "1000"}, %{"id" => "2", "dur" => "500"}] =
             hd(m.slides).structure.animations

    assert [%{counts: %{comments: 1}}] = hd(m.slides).related_parts["comments"]
    output = inspect(m, limit: :infinity, printable_limit: :infinity)
    refute output =~ "SECRET HASH"
    refute output =~ "SECRET COMMAND"
    refute output =~ "SECRET COMMENT"
  end

  test "Strict namespace, UTF16 metadata and relocated main part detection" do
    files =
      members()
      |> replace(
        ~c"ppt/presentation.xml",
        &String.replace(&1, @ns, "http://purl.oclc.org/ooxml/presentationml/main")
      )
      |> replace(~c"docProps/core.xml", fn data ->
        <<0xFF, 0xFE>> <> :unicode.characters_to_binary(data, :utf8, {:utf16, :little})
      end)

    m = metadata(pack(files))
    assert m.conformance == :strict
    assert m.properties.core.title == "Synthetic presentation"

    files =
      members()
      |> replace(~c"_rels/.rels", &String.replace(&1, "ppt/presentation.xml", "ppt/renamed.xml"))
      |> replace(
        ~c"[Content_Types].xml",
        &String.replace(&1, "/ppt/presentation.xml", "/ppt/renamed.xml")
      )
      |> Enum.map(fn
        {~c"ppt/presentation.xml", data} -> {~c"ppt/renamed.xml", data}
        {~c"ppt/_rels/presentation.xml.rels", data} -> {~c"ppt/_rels/renamed.xml.rels", data}
        entry -> entry
      end)

    m = metadata(pack(files))
    assert m.main_part == "ppt/renamed.xml"
    assert m.slide_count == 2
    assert m.complete
  end

  test "malformed XML, DTD and oversized slide parts fail boundedly" do
    for {body, warning} <- [
          {"<!DOCTYPE sld [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><sld>&x;</sld>",
           :incomplete_xml},
          {"<p:sld xmlns:p=\"#{@ns}\"><p:cSld>", :incomplete_xml},
          {:binary.copy("a", 9 * 1024 * 1024), :zip_part_limit}
        ] do
      file = members() |> replace(~c"ppt/slides/slide1.xml", fn _ -> body end) |> pack()
      m = metadata(file)
      refute m.complete
      refute hd(m.slides).complete
      assert {"ppt/slides/slide1.xml", warning} in m.warnings
      assert List.last(m.slides).complete
      assert m.properties.core.title == "Synthetic presentation"
      refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "file:///etc/passwd"
    end
  end

  test "unresolved slide targets, truncation and ordinary ZIP detection" do
    file =
      members()
      |> replace(
        ~c"ppt/_rels/presentation.xml.rels",
        &String.replace(&1, "slides/slide1.xml", "../../outside.xml")
      )
      |> pack()

    m = metadata(file)
    refute m.complete
    assert %{part: nil, complete: false, hidden: nil} = hd(m.slides)
    assert FormatParser.parse(pack([{~c"note.txt", "ppt/presentation.xml"}])).format == :zip
    truncated = binary_part(fixture(), 0, byte_size(fixture()) - 22)
    refute FormatParser.parse(truncated).intrinsics[:complete]
  end

  test "macro and signature part presence does not execute or decode the payload" do
    files =
      members()
      |> replace(
        ~c"[Content_Types].xml",
        &String.replace(
          &1,
          "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml",
          "application/vnd.ms-powerpoint.presentation.macroEnabled.main+xml"
        )
      )

    m =
      metadata(
        pack(
          files ++
            [
              {~c"ppt/vbaProject.bin", "MACRO SECRET"},
              {~c"_xmlsignatures/sig1.xml", "SIGNATURE SECRET"}
            ]
        )
      )

    assert m.macro_enabled
    assert m.signatures_present
    assert [%{part: "ppt/vbaProject.bin"}] = m.package.macro_parts
    assert [%{part: "_xmlsignatures/sig1.xml"}] = m.package.signature_parts
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "MACRO SECRET"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SIGNATURE SECRET"
  end
end
