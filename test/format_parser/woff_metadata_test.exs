defmodule FormatParser.WOFFMetadataTest do
  use ExUnit.Case, async: true
  import Bitwise

  defp fixture, do: File.read!("priv/test-generated-ttf.woff")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp patch(data, offset, replacement) do
    size = byte_size(replacement)
    <<before::binary-size(offset), _::binary-size(size), rest::binary>> = data
    before <> replacement <> rest
  end

  defp table_record(file, tag) do
    <<_::binary-12, count::16, _::binary-30, entries::binary>> = file
    <<entries::binary-size(count * 20), _::binary>> = entries
    records = for <<name::binary-4, _::binary-16 <- entries>>, do: name
    44 + Enum.find_index(records, &(&1 == tag)) * 20
  end

  defp align(n), do: n + rem(4 - rem(n, 4), 4)

  # Independently construct a single-table WOFF container, including original checksum.
  defp wrapper(tag, bytes, original_length, checksum, flavor \\ <<0, 1, 0, 0>>) do
    length = 64 + align(byte_size(bytes))
    padding = :binary.copy(<<0>>, align(byte_size(bytes)) - byte_size(bytes))

    <<"wOFF", flavor::binary-4, length::32, 1::16, 0::16, 28 + align(original_length)::32, 1::16,
      0::16, 0::160, tag::binary-4, 64::32, byte_size(bytes)::32, original_length::32,
      checksum::32, bytes::binary, padding::binary>>
  end

  defp checksum(data) do
    padding = :binary.copy(<<0>>, align(byte_size(data)) - byte_size(data))
    for <<word::32 <- data <> padding>>, reduce: 0, do: (sum -> band(sum + word, 0xFFFFFFFF))
  end

  defp replace_metadata(file, xml) do
    # Original WOFF fixture metadata starts at byte 2392 (header offset 24).
    metadata_offset = 2392
    compressed = :zlib.compress(xml)
    end_offset = metadata_offset + byte_size(compressed)
    data = binary_part(file, 0, metadata_offset) <> compressed

    data
    |> patch(8, <<end_offset::32>>)
    |> patch(28, <<byte_size(compressed)::32, byte_size(xml)::32, 0::32, 0::32>>)
  end

  test "independent original TrueType WOFF retains SFNT metadata and checksums" do
    parsed = FormatParser.parse(fixture())
    assert parsed.format == :woff and parsed.nature == :font
    m = parsed.intrinsics
    assert m.complete and m.checksum_valid
    assert m.glyph_count == 6 and m.cmap.unicode_codepoint_count == 5
    assert m.names.preferred.family == "Synthetic Geometry"
    assert m.variations["fvar"].axis_count == 2
    assert m.woff.header.version == {1, 2}
    assert m.woff.header.sfnt_format == :ttf
    assert m.woff.header.table_count == 25
    assert Enum.all?(m.woff.tables, & &1.checksum_valid)
    # WOFF directory decoded independently with Python struct (25 entries).
    assert m.woff.totals.compressed_table_count == 19
    assert_in_delta m.woff.totals.compression_ratio, 0.6411432604, 0.000001
    assert m.woff.header.private_offset == 2744
    assert m.woff.private_data == %{offset: 2744, length: 20, valid: true}
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "OPAQUE PRIVATE BLOCK"
  end

  test "independent CFF OpenType wrapped WOFF reuses CFF metadata" do
    m = metadata(File.read!("priv/test-generated-otf.woff"))
    assert m.complete and m.checksum_valid
    assert m.woff.header.sfnt_format == :otf
    assert m.glyph_count == 5 and m.cmap.unicode_codepoint_count == 4
    assert m.cff.version == {1, 0}
    assert hd(m.cff.fonts).glyph_count == 5
    assert m.woff.header.table_count == 13
  end

  test "extended metadata fields, localized text and custom extension grouping" do
    props = metadata(fixture()).woff.metadata.properties
    assert props.version == "1.0"
    assert props.unique_id.attributes["id"] == "org.example.synthetic"
    assert props.vendor.attributes["name"] == "Example Vendor"
    assert [%{attributes: %{"role" => "designer"}}] = props.credits

    assert [
             %{text: "Original geometry font", attributes: %{"lang" => "en"}},
             %{text: "Police originale", attributes: %{"lang" => "fr"}}
           ] = props.description.texts

    assert props.license.attributes["url"] == "https://example.invalid/license"
    assert props.licensee.attributes["name"] == "Example Licensee"

    assert Enum.any?(
             props.extensions,
             &match?(%{field: "value", extension: 1, item: 1, text: "Original"}, &1)
           )
  end

  test "malformed XML, DTD, oversized block and foreign/script markup do not pollute font metadata" do
    for xml <- [
          "<metadata version='1.0'><license>",
          "<!DOCTYPE metadata [<!ENTITY x SYSTEM 'file:///private/hidden'>]><metadata version='1.0'><description><text>&x;</text></description></metadata>",
          "<metadata version='99'/>",
          "<metadata version='1.0'>" <>
            String.duplicate("<vendor name='x'/>", 513) <> "</metadata>"
        ] do
      m = metadata(replace_metadata(fixture(), xml))
      assert m.glyph_count == 6
      assert m.woff.metadata.properties == nil
      assert :invalid_or_limited_woff_metadata in m.warnings
    end

    file =
      replace_metadata(
        fixture(),
        "<metadata version='1.0'><description><text>visible<script>PRIVATE SCRIPT</script><foreign:span xmlns:foreign='urn:unknown'>PRIVATE FOREIGN</foreign:span><span> text</span></text></description></metadata>"
      )

    m = metadata(file)
    assert [%{text: "visible text"}] = m.woff.metadata.properties.description.texts
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE SCRIPT"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE FOREIGN"
    huge = patch(fixture(), 32, <<0xFFFFFFFF::32>>)
    assert :invalid_or_limited_woff_metadata in metadata(huge).warnings
  end

  test "strict decompression rejects truncated, trailing, concatenated and overflow streams" do
    original = :binary.copy("a", 128 * 1024)
    compressed = :zlib.compress(original)

    assert metadata(wrapper("test", compressed, byte_size(original), 0xB0B08000)).woff.tables
           |> hd()
           |> Map.fetch!(:checksum_valid)

    for bad <- [
          binary_part(compressed, 0, byte_size(compressed) - 1),
          compressed <> "junk",
          compressed <> :zlib.compress("abc")
        ] do
      assert {"test", :invalid_woff_compressed_table} in metadata(
               wrapper("test", bad, byte_size(original), 0xB0B08000)
             ).warnings
    end

    assert {"test", :invalid_woff_compressed_table} in metadata(
             wrapper("test", compressed, 1024, 0)
           ).warnings

    assert {"test", :woff_table_size_limit} in metadata(
             wrapper("test", compressed, 0x01000000, 0)
           ).warnings

    assert {"test", :invalid_woff_compressed_table} in metadata(
             wrapper("test", compressed, byte_size(original) + 1, 0)
           ).warnings
  end

  test "directory bounds, alignment, duplicates, padding, size mismatch and checksum failure" do
    file = fixture()
    record = table_record(file, "head")
    assert {"head", :invalid_woff_table} in metadata(patch(file, record + 4, <<1::32>>)).warnings
    assert :duplicate_woff_tag in metadata(patch(file, record, "name")).warnings
    assert :woff_sfnt_size_mismatch in metadata(patch(file, 16, <<0::32>>)).warnings

    # COLR table starts at 1648; force head to overlap its stored range.
    m = metadata(patch(file, record + 4, <<1648::32>>))
    assert Enum.any?(m.warnings, &match?({_, :woff_table_overlap}, &1))
    refute Map.has_key?(m, :glyph_count)

    assert {"head", :sfnt_table_checksum_mismatch} in metadata(
             patch(file, record + 16, <<0::32>>)
           ).warnings

    # COLR's 27 stored bytes occupy 1648..1674, so byte 1675 must be zero.
    assert {"COLR", :invalid_woff_padding} in metadata(patch(file, 1675, <<1>>)).warnings
  end

  test "optional block overlap and malformed private offsets are inert" do
    file = patch(fixture(), 36, <<2392::32>>)
    m = metadata(file)
    assert m.glyph_count == 6
    assert m.woff.metadata.properties == nil
    assert :invalid_woff_private_data in m.warnings
    assert :invalid_or_limited_woff_metadata in m.warnings
    assert :woff_length_mismatch in metadata(patch(fixture(), 8, <<0::32>>)).warnings
    assert :invalid_woff_reserved in metadata(patch(fixture(), 14, <<1::16>>)).warnings
  end

  test "legacy stub, all truncated prefixes, unknown flavor and extreme counts" do
    assert %FormatParser.Font{format: :woff, intrinsics: %{warnings: [:truncated_woff_header]}} =
             FormatParser.parse(File.read!("priv/test.woff"))

    for n <- 4..byte_size(fixture()), rem(n, 7) == 4 do
      assert %FormatParser.Font{format: :woff} = FormatParser.parse(binary_part(fixture(), 0, n))
    end

    assert :woff_table_count_limit in metadata(patch(fixture(), 12, <<65_535::16>>)).warnings
    m = metadata(wrapper("test", <<1, 2, 3>>, 3, checksum(<<1, 2, 3>>), "typ1"))
    assert :unsupported_woff_flavor in m.warnings
    assert hd(m.woff.tables).checksum_valid
    assert FormatParser.parse(File.read!("priv/test.woff2")).format == :woff2
  end
end
