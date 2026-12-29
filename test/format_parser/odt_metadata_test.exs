defmodule FormatParser.ODTMetadataTest do
  use ExUnit.Case, async: true
  @office "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
  @meta "urn:oasis:names:tc:opendocument:xmlns:meta:1.0"
  @mime "application/vnd.oasis.opendocument.text"

  defp fixture, do: File.read!("priv/test-generated-metadata.odt")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp members(file \\ fixture()) do
    {:ok, files} = :zip.extract(file, [:memory])
    files
  end

  defp pack(files) do
    {:ok, {_, binary}} =
      :zip.create(~c"test.odt", files, [:memory, {:uncompress, [~c"mimetype"]}])

    binary
  end

  defp replace(files, name, fun) do
    Enum.map(files, fn
      {^name, data} -> {name, fun.(data)}
      pair -> pair
    end)
  end

  test "independently generated ODT root metadata, typed properties, cached statistics" do
    parsed = FormatParser.parse(fixture())
    assert parsed.format == :odt
    assert parsed.nature == :document
    m = parsed.intrinsics
    assert m.complete
    assert m.mimetype == @mime
    assert m.package.mimetype_conformant
    assert m.version == "1.2"
    assert m.properties.properties.title == "Synthetic ODT"
    assert m.properties.properties.creator == "Example Author"
    assert m.properties.properties.created.utc == ~U[2026-01-02 03:04:05Z]
    assert m.properties.properties.editing_duration.seconds == 3723.0
    assert m.properties.properties.editing_cycles == 3
    assert m.properties.keywords == ["Example keyword"]

    assert [
             %{name: "Approved", value: true},
             %{name: "Count", value: 42.5},
             %{name: "Review", value: %{date: ~D[2026-02-01]}}
           ] = m.properties.custom

    assert m.page_count == 2 and m.page_count_source == :declared_statistics
    assert m.properties.statistics["paragraph-count"] == 6
  end

  test "structure, page layout, master page, settings, and inert hyperlinks without content" do
    m = metadata(fixture())
    s = m.structure
    assert s.counts.headings == 1
    assert s.counts.sections == 1
    assert s.counts.lists == 1
    assert s.counts.table_cells == 1
    assert s.counts.annotations == 1
    assert s.heading_levels == %{"1" => 1}
    assert [%{name: "ExampleSection"}] = s.sections
    assert [%{name: "ExampleTable"}] = s.tables
    assert [%{name: "ExampleAnnotation"}] = s.annotations
    assert s.style_usage["ExampleParagraph"] == 1

    assert [
             %{
               name: "ExampleLayout",
               geometry: geometry,
               properties: %{"print-orientation" => "portrait"}
             }
           ] = m.styles.page_layouts

    assert_in_delta geometry["page-width"].points, 595.2756, 0.001
    assert_in_delta geometry["page-height"].points, 841.8898, 0.001

    assert [%{name: "ExampleMaster", page_layout: "ExampleLayout", headers: 1}] =
             m.styles.master_pages

    assert [%{name: "ExampleList", levels: [%{level: 1, num_format: "1"}]}] = m.styles.list_styles
    assert m.settings.values["ZoomValue"].value == 120
    refute Map.has_key?(m.settings.values, "PrinterName")
    assert [%{external: true, present: false, href: "https://example.invalid/"}] = s.references
    output = inspect(m, limit: :infinity, printable_limit: :infinity)

    for secret <- [
          "BODY SECRET",
          "HEADING SECRET",
          "HEADER SECRET",
          "LIST SECRET",
          "CELL SECRET",
          "COMMENT SECRET",
          "COMMENT AUTHOR",
          "LINK SECRET",
          "PRINTER SECRET"
        ] do
      refute output =~ secret
    end
  end

  test "existing real fixture only root meta.xml contributes document metadata, nested object is descriptor only" do
    file = File.read!("priv/test.odt")
    m = metadata(file)
    assert m.complete and m.page_count == 4
    assert m.properties.statistics["word-count"] == 913
    assert m.properties.statistics["paragraph-count"] == 40
    assert Enum.any?(m.package.inventory.embedded_parts, &(&1.path == "Object 1/"))

    assert Enum.any?(
             m.structure.references,
             &(&1.kind == "object" and &1.directory and &1.present)
           )

    file =
      members(file)
      |> replace(~c"Object 1/meta.xml", fn _ ->
        "<office:document-meta xmlns:office=\"#{@office}\" xmlns:meta=\"#{@meta}\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\"><office:meta><dc:title>NESTED SECRET</dc:title><meta:document-statistic meta:page-count=\"999\"/></office:meta></office:document-meta>"
      end)
      |> pack()

    m = metadata(file)
    assert m.page_count == 4
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "NESTED SECRET"
  end

  test "tracked changes, scripts and signatures are metadata-only, encrypted root metadata skipped" do
    files =
      members()
      |> replace(~c"content.xml", fn data ->
        String.replace(
          data,
          "<office:text>",
          "<office:text><text:tracked-changes text:protection-key=\"SECRET KEY\"><text:changed-region text:id=\"ct1\"><text:deletion><office:change-info/><text:p>DELETION SECRET</text:p></text:deletion></text:changed-region></text:tracked-changes>"
        )
      end)
      |> replace(~c"META-INF/manifest.xml", fn data ->
        String.replace(
          data,
          ~s(<manifest:file-entry manifest:full-path="meta.xml" manifest:media-type="text/xml"/>),
          ~s(<manifest:file-entry manifest:full-path="meta.xml" manifest:media-type="text/xml"><manifest:encryption-data manifest:checksum-type="SHA1" manifest:checksum="SECRET CHECKSUM"><manifest:algorithm manifest:algorithm-name="aes256" manifest:initialisation-vector="SECRET IV"/><manifest:key-derivation manifest:key-derivation-name="PBKDF2" manifest:iteration-count="1024" manifest:salt="SECRET SALT"/></manifest:encryption-data></manifest:file-entry>)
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

    assert m.structure.counts.deletions == 1
    assert m.structure.tracked_changes_protected
    assert [%{id: "ct1"}] = m.structure.changed_regions
    assert m.security.macros_present and m.security.signatures_present
    assert [%{signature_count: 1}] = m.security.signatures
    assert m.security.encrypted

    assert [%{path: "meta.xml", encryption: %{"algorithm" => %{"algorithm-name" => "aes256"}}}] =
             m.security.encrypted_resources

    assert {"meta.xml", :encrypted_odf_part} in m.warnings
    assert m.properties.properties == %{}
    refute m.complete
    output = inspect(m, limit: :infinity, printable_limit: :infinity)

    for secret <- [
          "SECRET KEY",
          "SECRET IV",
          "SECRET SALT",
          "SECRET CHECKSUM",
          "SCRIPT SECRET",
          "SIGNATURE SECRET",
          "DELETION SECRET"
        ] do
      refute output =~ secret
    end
  end

  test "malformed XML, DTD, oversized content and manifest mismatches are bounded" do
    for {body, warning} <- [
          {"<!DOCTYPE document-content [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><document-content>&x;</document-content>",
           :incomplete_xml},
          {"<office:document-content xmlns:office=\"#{@office}\"><office:body>", :incomplete_xml},
          {:binary.copy("a", 9 * 1024 * 1024), :zip_part_limit}
        ] do
      m = metadata(members() |> replace(~c"content.xml", fn _ -> body end) |> pack())
      refute m.complete
      assert {"content.xml", warning} in m.warnings
      assert m.properties.properties.title == "Synthetic ODT"
      refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "file:///etc/passwd"
    end

    m =
      metadata(
        members()
        |> replace(
          ~c"META-INF/manifest.xml",
          &String.replace(&1, @mime, "application/vnd.oasis.opendocument.spreadsheet")
        )
        |> pack()
      )

    refute m.complete
    assert :manifest_mimetype_mismatch in m.warnings
  end

  test "exact MIME detection, legacy truncation and other ODF format routing" do
    assert FormatParser.parse(pack([{~c"note.txt", @mime}])).format == :zip
    assert FormatParser.parse(pack([{~c"mimetype", @mime <> " "}])).format == :zip

    for {suffix, format} <- [{"spreadsheet", :ods}, {"presentation", :odp}, {"formula", :odf}] do
      assert FormatParser.parse(
               pack([{~c"mimetype", "application/vnd.oasis.opendocument." <> suffix}])
             ).format == format
    end

    truncated = binary_part(fixture(), 0, byte_size(fixture()) - 22)
    assert FormatParser.parse(truncated).format == :odt
    refute metadata(truncated).complete
  end

  test "unsafe linked resource paths and extreme style lengths remain inert" do
    files =
      members()
      |> replace(
        ~c"content.xml",
        &String.replace(&1, "https://example.invalid/", "../../outside.xml")
      )
      |> replace(~c"styles.xml", &String.replace(&1, "21cm", "1e308cm"))

    m = metadata(pack(files))
    assert [%{part: nil, present: false}] = m.structure.references
    assert [%{geometry: %{"page-width" => %{points: nil}}}] = m.styles.page_layouts
  end

  test "ODF 1.3 version descriptors and UTF16 root metadata" do
    files =
      members()
      |> Enum.map(fn
        {name, data}
        when name in [~c"meta.xml", ~c"content.xml", ~c"styles.xml", ~c"settings.xml"] ->
          {name, String.replace(data, "office:version=\"1.2\"", "office:version=\"1.3\"")}

        entry ->
          entry
      end)
      |> replace(~c"meta.xml", fn data ->
        <<0xFF, 0xFE>> <> :unicode.characters_to_binary(data, :utf8, {:utf16, :little})
      end)

    m = metadata(pack(files))
    assert m.version == "1.3"
    assert m.properties.version == "1.3"
    assert m.properties.properties.title == "Synthetic ODT"
    assert Enum.all?(m.warnings, &match?({"mimetype", :nonconformant_odf_mimetype}, &1))
  end
end
