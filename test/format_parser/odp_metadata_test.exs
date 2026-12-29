defmodule FormatParser.ODPMetadataTest do
  use ExUnit.Case, async: true
  @office "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
  @mime "application/vnd.oasis.opendocument.presentation"

  defp fixture, do: File.read!("priv/test-generated-metadata.odp")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp members do
    {:ok, files} = :zip.extract(fixture(), [:memory])
    files
  end

  defp pack(files) do
    {:ok, {_, binary}} =
      :zip.create(~c"test.odp", files, [:memory, {:uncompress, [~c"mimetype"]}])

    binary
  end

  defp replace(files, name, fun) do
    Enum.map(files, fn
      {^name, data} -> {name, fun.(data)}
      pair -> pair
    end)
  end

  test "independent ODP fixture metadata, ordered slides, hidden style, master and notes geometry" do
    parsed = FormatParser.parse(fixture())
    assert parsed.format == :odp and parsed.nature == :document
    m = parsed.intrinsics
    assert m.complete and m.package.mimetype_conformant
    assert m.version == "1.2"
    assert m.properties.properties.title == "Synthetic ODP"
    assert m.properties.properties.creator == "Example Author"
    assert m.properties.properties.created.utc == ~U[2026-01-02 03:04:05Z]
    assert [%{name: "Approved", value: true}] = m.properties.custom
    assert m.slide_count == 2 and m.hidden_slide_count == 1

    assert [%{index: 1, name: "First", hidden: false}, %{index: 2, name: "Second", hidden: true}] =
             m.slides

    assert m.canvas.width.raw == "28cm"
    assert_in_delta m.canvas.width.points, 793.7008, 0.001
    assert m.canvas.height.raw == "15.75cm"
    assert m.canvas.orientation == "landscape"
    [slide, _] = m.slides
    assert slide.master.page_layout == "WideLayout"
    assert slide.master.name == "ExampleMaster"
    assert slide.notes_canvas.width.raw == "21cm"
    assert slide.notes_canvas.height.raw == "29.7cm"

    assert %{name: "ExamplePresentationLayout", placeholders: [%{object: "title"}]} =
             slide.presentation_layout_descriptor

    assert [%{name: "ExampleShow", pages: ["Second", "First"]}] = m.presentation.custom_shows
    assert m.presentation.settings["animations"] == "true"
  end

  test "slide shape/table/media, notes and annotation counts without content or image payload" do
    m = metadata(fixture())
    [slide, _] = m.slides
    assert slide.counts.frames == 3
    assert slide.counts.rectangles == 1
    assert slide.counts.images == 1
    assert slide.counts.text_boxes == 1
    assert slide.counts.tables == 1
    assert slide.counts.annotations == 1
    assert slide.notes_counts.frames == 1
    assert slide.notes_counts.paragraphs == 1
    assert slide.annotation_counts.paragraphs == 1
    assert [%{name: "ExampleAnnotation"}] = slide.annotations
    assert slide.placeholder_classes == %{"title" => 1, "table" => 1}

    assert [
             %{
               name: "ExampleTable",
               dimensions: %{rows: 3, columns: 2, represented_cells: 6},
               logical_counts: %{cells: 6}
             }
           ] = slide.tables

    assert slide.page_properties.presentation["transition-type"] == "automatic"
    assert slide.page_properties.presentation["duration"] == "PT3S"
    assert slide.page_properties.presentation["transition-speed"] == "fast"

    assert [
             %{kind: "a", external: true, present: false, href: "https://example.invalid/"},
             %{kind: "image", present: true, size: 73}
           ] = slide.references

    assert [%{media_type: "image/png", size: 73}] = m.package.inventory.media_parts
    output = inspect(m, limit: :infinity, printable_limit: :infinity)

    for secret <- [
          "SLIDE SECRET",
          "LINK SECRET",
          "NOTES SECRET",
          "TABLE SECRET",
          "COMMENT SECRET",
          "COMMENT AUTHOR",
          "HIDDEN SECRET"
        ],
        do: refute(output =~ secret)
  end

  test "inherited hidden and transition styles; animation, transition, chart and custom declaration descriptors remain inert" do
    files =
      members()
      |> replace(~c"content.xml", fn data ->
        data
        |> String.replace(~s(draw:style-name="Hidden"), ~s(draw:style-name="InheritedHidden"))
        |> String.replace(
          "</office:automatic-styles>",
          "<style:style style:name=\"InheritedHidden\" style:family=\"drawing-page\" style:parent-style-name=\"Hidden\"/></office:automatic-styles>"
        )
        |> String.replace(
          "</draw:page>",
          "<anim:par xmlns:anim=\"urn:oasis:names:tc:opendocument:xmlns:animation:1.0\" xmlns:smil=\"urn:oasis:names:tc:opendocument:xmlns:smil-compatible:1.0\"><anim:animate smil:dur=\"PT1S\" smil:targetElement=\"shape1\" smil:from=\"SECRET FROM\"/><anim:transitionFilter smil:type=\"fade\" smil:dur=\"PT2S\"/><anim:command anim:command=\"SECRET COMMAND\"/><anim:audio xlink:href=\"https://example.invalid/audio.ogg\"/></anim:par><draw:frame><draw:object xlink:href=\"./Object 1\"/></draw:frame></draw:page>",
          global: false
        )
        |> String.replace(
          "</office:presentation>",
          "<presentation:header-decl presentation:name=\"HeaderExample\">SECRET HEADER</presentation:header-decl></office:presentation>"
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

    slide = hd(m.slides)
    assert List.last(m.slides).hidden
    assert slide.animation_count == 5
    assert slide.counts["animate"] == 1
    assert slide.counts["command"] == 1
    assert [%{"type" => "fade", "dur" => "PT2S"}] = slide.transitions

    assert Enum.any?(
             slide.animations,
             &(&1.kind == "animate" and &1.timing["targetElement"] == "shape1")
           )

    assert Enum.any?(slide.references, &(&1.kind == "audio" and &1.external))
    assert Enum.any?(slide.references, &(&1.kind == "object" and &1.directory and &1.present))

    assert Enum.any?(
             m.package.inventory.embedded_parts,
             &(&1.path == "Object 1/" and
                 &1.media_type == "application/vnd.oasis.opendocument.chart")
           )

    assert [%{name: "HeaderExample", kind: "header-decl"}] = m.presentation.declarations
    assert m.properties.properties.title == "Synthetic ODP"
    output = inspect(m, limit: :infinity, printable_limit: :infinity)

    for secret <- ["SECRET FROM", "SECRET COMMAND", "SECRET HEADER", "NESTED SECRET"],
        do: refute(output =~ secret)
  end

  test "trillion table repeats use arithmetic and invalid or clipped repeats emit warning" do
    m =
      metadata(
        members()
        |> replace(~c"content.xml", fn data ->
          data
          |> String.replace(
            ~s(table:number-rows-repeated="3"),
            ~s(table:number-rows-repeated="1000000000000")
          )
          |> String.replace(
            ~s(table:number-columns-repeated="2"),
            ~s(table:number-columns-repeated="1000000000000")
          )
        end)
        |> pack()
      )

    assert [
             %{
               dimensions: %{
                 rows: 1_000_000_000_000,
                 columns: 1_000_000_000_000,
                 represented_cells: 1_000_000_000_000_000_000_000_000
               }
             }
           ] = hd(m.slides).tables

    m =
      metadata(
        members()
        |> replace(
          ~c"content.xml",
          &String.replace(
            &1,
            ~s(table:number-rows-repeated="3"),
            ~s(table:number-rows-repeated="99999999999999999")
          )
        )
        |> pack()
      )

    refute m.complete
    assert :invalid_or_clipped_presentation_table_repeats in m.warnings
    assert [%{dimensions: %{rows: 1_000_000_000_000}, invalid_repeats: 1}] = hd(m.slides).tables
  end

  test "encrypted content and signature/macros indicate protection, no content decryption" do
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
    assert m.slide_count == 0
    assert m.properties.properties.title == "Synthetic ODP"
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
      assert m.properties.properties.title == "Synthetic ODP"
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

    assert Enum.any?(
             hd(m.slides).references,
             &(&1.kind == "a" and is_nil(&1.part) and not &1.present)
           )

    assert FormatParser.parse(pack([{~c"note.txt", @mime}])).format == :zip
    assert FormatParser.parse(pack([{~c"mimetype", @mime <> " "}])).format == :zip
    truncated = binary_part(fixture(), 0, byte_size(fixture()) - 22)
    assert FormatParser.parse(truncated).format == :odp
    refute metadata(truncated).complete
  end

  test "ODF 1.3 and UTF16 root metadata" do
    files =
      members()
      |> Enum.map(fn
        {name, data} when name in [~c"meta.xml", ~c"content.xml", ~c"styles.xml"] ->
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
    assert m.slide_count == 2
    assert Enum.all?(m.warnings, &match?({"mimetype", :nonconformant_odf_mimetype}, &1))
  end
end
