defmodule FormatParser.DOCXMetadataTest do
  use ExUnit.Case, async: true

  defp fixture, do: File.read!("priv/test-generated-metadata.docx")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp members do
    {:ok, files} = :zip.extract(fixture(), [:memory])
    files
  end

  defp pack(files) do
    {:ok, {_, binary}} = :zip.create(~c"test.zip", files, [:memory])
    binary
  end

  defp replace(name, fun) do
    members()
    |> Enum.map(fn
      {^name, data} -> {name, fun.(data)}
      pair -> pair
    end)
    |> pack()
  end

  test "relocated DOCX main part and properties are resolved via OPC relationship targets" do
    parsed = FormatParser.parse(fixture())
    assert parsed.format == :docx
    assert parsed.nature == :document
    m = parsed.intrinsics
    assert m.complete
    assert m.main_part == "body/main.xml"
    assert m.conformance == :transitional
    assert m.properties.core.title == "Example & metadata"
    assert m.properties.core.creator == "Example Author"
    assert m.properties.core.created.utc == ~U[2026-01-02 02:04:05Z]
    assert m.properties.extended.words == 4
    assert m.properties.extended.shared_document == false
    assert m.page_count == 2
    assert m.page_count_source == :declared_extended_properties

    assert [
             %{name: "Example", type: "i4", value: 42},
             %{name: "Approved", type: "bool", value: true}
           ] = m.properties.custom
  end

  test "body and related story counts, section geometry, protection and relationships without content" do
    m = metadata(fixture())
    assert m.structure.counts.paragraphs == 2
    assert m.structure.counts.tables == 1
    assert m.structure.counts.hyperlinks == 1
    assert m.structure.explicit_page_breaks == 1
    assert m.structure.styles == %{"Heading1" => 1}
    assert [section] = m.structure.sections
    assert section["pgSz"] == %{"w" => "12240", "h" => "15840"}
    assert section["headerReference"] == [%{id: "r2", type: "default"}]
    assert m.structure.font_names == ["Example Font"]
    assert m.structure.style_definitions.count == 1

    assert m.structure.settings["documentProtection"] == %{
             "edit" => "readOnly",
             "enforcement" => "1"
           }

    assert [%{counts: %{"p" => 1}}] = m.structure.related_story_counts["header"]
    assert m.external_relationship_count == 1

    assert [%{part: nil, present: false, target: "https://example.invalid/"}] =
             Enum.filter(m.relationships, &(&1.mode == "External"))

    assert %{part: "media/example.bin", present: true} = List.last(m.relationships)
    output = inspect(m, limit: :infinity, printable_limit: :infinity)
    refute output =~ "BODY SECRET"
    refute output =~ "HEADER SECRET"
    refute output =~ "EMBEDDED SECRET"
    refute output =~ "SECRET HASH"
  end

  test "existing real fixture remains recognized, with data descriptor ZIP entries" do
    m = metadata(File.read!("priv/test.docx"))
    assert m.complete
    assert m.package.part_count == 12
    assert [%{content_type: "image/jpeg", size: 102_117}] = m.package.media_parts
    assert m.properties.core.language == "en-US"
  end

  test "DTD and malformed main XML are not expanded or mistaken for complete documents" do
    for document <- [
          "<!DOCTYPE doc [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><doc>&x;</doc>",
          "<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body>"
        ] do
      m = metadata(replace(~c"body/main.xml", fn _ -> document end))
      refute m.complete
      assert {"body/main.xml", :incomplete_xml} in m.warnings
      refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "file:///etc/passwd"
    end
  end

  test "oversized part is skipped even if it compresses to a small ZIP" do
    file = replace(~c"body/main.xml", fn _ -> :binary.copy("a", 9 * 1024 * 1024) end)
    assert byte_size(file) < 64 * 1024
    m = metadata(file)
    refute m.complete
    assert {"body/main.xml", :zip_part_limit} in m.warnings
    assert m.properties.core.title == "Example & metadata"
  end

  test "internal traversal, external targets, and invalid path are never resolved" do
    file =
      replace(~c"body/_rels/main.xml.rels", fn data ->
        String.replace(data, "../media/example.bin", "../../outside.bin")
      end)

    m = metadata(file)
    assert %{part: nil, present: false, target: "../../outside.bin"} = List.last(m.relationships)

    malicious = pack(members() ++ [{~c"../outside.txt", "secret"}])
    refute FormatParser.parse(malicious).intrinsics[:complete]
  end

  test "ZIP CRC mismatch or truncated directory does not decode unverified metadata" do
    file = fixture()
    # Corrupt central CRC for main XML while preserving all offsets.
    [head, _] = :binary.split(file, <<80, 75, 1, 2>>)
    dir = byte_size(head)
    binary = corrupt_crc(file, dir, "body/main.xml")
    m = metadata(binary)
    refute m.complete
    assert {"body/main.xml", :invalid_zip_part} in m.warnings
    truncated = binary_part(file, 0, byte_size(file) - 22)
    refute FormatParser.parse(truncated).intrinsics[:complete]
  end

  defp corrupt_crc(file, offset, target) do
    rest = binary_part(file, offset, byte_size(file) - offset)

    <<80, 75, 1, 2, _::binary-size(12), crc::little-32, _::binary-size(8), n::little-16,
      e::little-16, c::little-16, _::binary-size(12), name::binary-size(n), _::binary>> = rest

    if name == target do
      <<head::binary-size(offset + 16), _::binary-size(4), tail::binary>> = file
      head <> <<Bitwise.bxor(crc, 1)::little-32>> <> tail
    else
      corrupt_crc(file, offset + 46 + n + e + c, target)
    end
  end

  test "Strict namespace and UTF-16 properties" do
    file =
      replace(~c"body/main.xml", fn data ->
        String.replace(
          data,
          "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
          "http://purl.oclc.org/ooxml/wordprocessingml/main"
        )
      end)

    assert metadata(file).conformance == :strict

    file =
      replace(~c"meta/core.xml", fn data ->
        <<0xFF, 0xFE>> <> :unicode.characters_to_binary(data, :utf8, {:utf16, :little})
      end)

    assert metadata(file).properties.core.title == "Example & metadata"
  end

  test "valid ZIP with only a textual word directory reference is not DOCX" do
    assert FormatParser.parse(pack([{~c"note.txt", "word/document.xml"}])).format == :zip
  end
end
