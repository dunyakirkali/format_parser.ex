defmodule FormatParser.WOFF2MetadataTest do
  use ExUnit.Case, async: true
  import Bitwise

  defp fixture, do: File.read!("priv/test-generated-ttf.woff2")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp patch(data, offset, replacement) do
    size = byte_size(replacement)
    <<before::binary-size(offset), _::binary-size(size), rest::binary>> = data
    before <> replacement <> rest
  end

  # Only directory/range semantics are being tested here; the synthetic
  # stream byte has a legal WBITS code but is not claimed to be decodable.
  defp wrapper(directory, count, flavor \\ <<0, 1, 0, 0>>, collection \\ <<>>, stream \\ <<0x0B>>) do
    length = 48 + byte_size(directory) + byte_size(collection) + byte_size(stream)

    <<"wOF2", flavor::binary-4, length::32, count::16, 0::16, 12::32, byte_size(stream)::32,
      1::16, 0::16, 0::160, directory::binary, collection::binary, stream::binary>>
  end

  defp table(m, tag), do: Enum.find(m.woff2.tables, &(&1.tag == tag))

  test "independent original transformed WOFF2 table inventory matches fontTools" do
    m = metadata(fixture())
    assert m.container_complete and not m.complete
    assert m.warnings == [:woff2_brotli_payload_not_decoded]
    assert m.woff2.header.sfnt_format == :ttf
    assert m.woff2.header.table_count == 25
    assert m.woff2.header.total_sfnt_size == 3264
    assert m.woff2.totals.original_table_bytes == 2834
    assert m.woff2.totals.stream_table_bytes == 2791
    assert m.woff2.totals.transformed_table_count == 3

    assert %{transform: :glyf, original_length: 120, transform_length: 102, stream_offset: 961} =
             table(m, "glyf")

    assert %{transform: :loca, original_length: 14, transform_length: 0, stream_offset: 1214} =
             table(m, "loca")

    assert %{transform: :hmtx, original_length: 14, transform_length: 3, stream_offset: 1187} =
             table(m, "hmtx")

    assert %{known_tag_index: nil, tag: "STAT"} = table(m, "STAT")
    assert m.woff2.compressed_data.expected_decompressed_length == 2791
    assert m.woff2.compressed_data.window_bits == 22
    refute m.woff2.payload_decoded
    refute m.woff2.sfnt_metadata_available
    refute Map.has_key?(m, :glyph_count)
    assert Enum.all?(m.woff2.tables, &is_nil(&1.checksum_valid))
  end

  test "CFF and null-transformed TrueType use original lengths; glyph null version is three" do
    otf = metadata(File.read!("priv/test-generated-otf.woff2"))
    assert otf.container_complete
    assert otf.woff2.header.sfnt_format == :otf
    assert otf.woff2.header.table_count == 13
    assert otf.woff2.totals.stream_table_bytes == 1289
    assert otf.woff2.totals.transformed_table_count == 0

    assert %{tag: "CFF ", original_length: 205, transform: :none, stream_offset: 0} =
             table(otf, "CFF ")

    ttf = metadata(File.read!("priv/test-generated-null-transform.woff2"))
    assert ttf.container_complete
    assert ttf.woff2.totals.stream_table_bytes == 2834
    assert ttf.woff2.totals.transformed_table_count == 0

    assert %{transform_version: 3, transform: :none, transform_length: nil, stream_length: 120} =
             table(ttf, "glyf")

    assert %{transform_version: 3, transform: :none, transform_length: nil, stream_length: 14} =
             table(ttf, "loca")
  end

  test "reference-generated TrueType collection preserves per-face indices and shared tables" do
    m = metadata(File.read!("priv/test-generated-collection.woff2"))
    assert m.container_complete
    assert m.woff2.header.sfnt_format == :collection
    assert m.woff2.header.table_count == 26
    assert m.woff2.totals.stream_table_bytes == 4123
    assert m.woff2.totals.original_table_bytes == 4155
    assert m.woff2.totals.reconstructed_size_reference == 5020
    assert m.woff2.terminal_padding_bytes == 3
    c = m.woff2.collection
    assert c.font_count == 2 and c.reference_count == 50
    assert length(c.shared_table_indices) == 24
    assert c.unreferenced_table_indices == []
    assert [a, b] = c.fonts
    assert a.table_count == 25 and b.table_count == 25
    assert a.table_tags == b.table_tags
    assert a.table_indices != b.table_indices

    assert Enum.at(a.table_indices, Enum.find_index(a.table_tags, &(&1 == "name"))) !=
             Enum.at(b.table_indices, Enum.find_index(b.table_tags, &(&1 == "name")))
  end

  test "extended metadata and private blocks have bounded descriptors, not payloads" do
    m = metadata(fixture())

    assert %{
             compression: :brotli,
             original_length: 129,
             compressed_length: 89,
             window_bits: 22,
             valid: true,
             decoded: false,
             properties: nil
           } = m.woff2.metadata

    assert m.woff2.private_data == %{
             offset: m.woff2.header.private_offset,
             length: 20,
             valid: true
           }

    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "OPAQUE PRIVATE BLOCK"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "Example Vendor"
    # Independent WOFF2 header/directory walk: compressed stream 107,
    # extended metadata 1276, private data 1368.
    assert m.woff2.compressed_data.offset == 107
    assert m.woff2.header.metadata_offset == 1276
    bad = metadata(patch(fixture(), 28, <<1272::32>>))
    assert :invalid_woff2_metadata_block in bad.warnings
    assert not bad.woff2.metadata.valid
    bad = metadata(patch(fixture(), 40, <<1276::32>>))
    assert :invalid_woff2_private_block in bad.warnings
    assert :invalid_woff2_metadata_block in bad.warnings
    bad = metadata(patch(fixture(), 1276, <<0x11>>))
    assert :invalid_woff2_metadata_block in bad.warnings
    bad = metadata(patch(fixture(), 107, <<0x11>>))
    assert :invalid_woff2_compressed_block in bad.warnings
  end

  test "UIntBase128 is canonical and uint32 bounded including five-byte maximum" do
    good = metadata(wrapper(<<63, "test", 0x8F, 0xFF, 0xFF, 0xFF, 0x7F>>, 1))

    assert %{tag: "test", original_length: 0xFFFFFFFF, directory_length: 10} =
             hd(good.woff2.tables)

    assert good.woff2.compressed_data.expected_decompressed_length == 0xFFFFFFFF

    for bytes <- [
          <<0x80, 0>>,
          <<0x90, 0x80, 0x80, 0x80, 0>>,
          <<0x81, 0x80, 0x80, 0x80, 0x80, 0>>,
          <<0x81>>
        ] do
      m = metadata(wrapper(<<63, "test", bytes::binary>>, 1, <<0, 1, 0, 0>>, <<>>, <<>>))
      assert {:invalid_woff2_directory_entry, 0} in m.warnings
      assert m.woff2.compressed_data == nil
      assert m.woff2.totals.inventory_complete == false
    end

    m = metadata(wrapper(<<63, "abc">>, 1, "OTTO", <<>>, <<>>))
    assert {:invalid_woff2_directory_entry, 0} in m.warnings
    m = metadata(wrapper(<<1, 1, 63, "head", 1>>, 2))
    assert :duplicate_woff2_table_tag in m.warnings
  end

  test "unknown transformations, explicit known tags, paired order and transformed loca constraints" do
    cases = [
      {<<0x40, 4, 2>>, 1, {0, "cmap", :unsupported_woff2_transform}},
      {<<10, 4, 3, 11, 4, 1>>, 2, {1, "loca", :invalid_woff2_loca_transform_length}},
      {<<10, 4, 3, 0xCB, 4>>, 2, :mismatched_woff2_glyf_loca_transform},
      {<<0xCB, 4, 0xCA, 4>>, 2, :invalid_woff2_glyf_loca_order},
      {<<0x43, 4, 2>>, 1, :invalid_woff2_hmtx_transform_flavor}
    ]

    for {dir, count, warning} <- cases do
      assert warning in metadata(wrapper(dir, count)).warnings
    end

    m = metadata(wrapper(<<63, "glyf", 4, 3, 63, "loca", 4, 0>>, 2))
    assert m.container_complete
    assert table(m, "glyf").transform == :glyf
    assert table(m, "loca").transform == :loca
  end

  test "collection alternate 255UInt16 encodings and invalid references are bounded" do
    directory = <<1, 4, 5, 4>>
    # 253 followed by a uint16 is a valid, non-minimal encoding.
    collection =
      <<0x20000::32, 253, 2::16, 253, 2::16, 0x00010000::32, 253, 0::16, 1, 1, "OTTO", 253,
        1::16>>

    m = metadata(wrapper(directory, 2, "ttcf", collection))
    assert m.container_complete
    assert m.woff2.collection.version == 0x20000
    assert m.woff2.collection.shared_table_indices == [1]

    invalid = <<0x10000::32, 1, 3, 0x00010000::32, 0, 0, 255, 0>>
    m = metadata(wrapper(directory, 2, "ttcf", invalid))
    assert {0, :invalid_woff2_collection_table_index} in m.warnings
    assert {0, :duplicate_woff2_collection_table_index} in m.warnings
    assert :unreferenced_woff2_collection_tables in m.warnings

    assert :invalid_or_limited_woff2_collection_count in metadata(
             wrapper(directory, 2, "ttcf", <<0x10000::32, 253, 65_535::16>>)
           ).warnings
  end

  test "collection outline pair indices may not be cross-linked" do
    # Two distinct null-transform glyf/loca pairs.
    dir = <<0xCA, 4, 0xCB, 4, 0xCA, 4, 0xCB, 4>>
    collection = <<0x10000::32, 2, 2, 0x00010000::32, 0, 1, 2, 0x00010000::32, 0, 3>>
    m = metadata(wrapper(dir, 4, "ttcf", collection))
    assert {1, :nonadjacent_woff2_collection_glyf_loca} in m.warnings
    assert :mismatched_woff2_shared_outline_pair in m.warnings
  end

  test "limits, original size reference, historic stub, terminal padding and all truncated prefixes" do
    stub = metadata(File.read!("priv/test.woff2"))
    assert :woff2_table_count_limit in stub.warnings
    refute stub.complete
    assert :woff2_table_count_limit in metadata(patch(fixture(), 12, <<65_535::16>>)).warnings
    assert :woff2_length_mismatch in metadata(patch(fixture(), 8, <<0::32>>)).warnings
    assert :invalid_woff2_reserved in metadata(patch(fixture(), 14, <<1::16>>)).warnings

    assert :invalid_woff2_compressed_block in metadata(patch(fixture(), 20, <<0xFFFFFFFF::32>>)).warnings

    changed = metadata(patch(fixture(), 16, <<0xFFFFFFFF::32>>))
    assert changed.container_complete
    refute changed.woff2.totals.declared_size_matches_reference

    coll = File.read!("priv/test-generated-collection.woff2")

    assert :woff2_trailing_or_missing_data in metadata(patch(coll, byte_size(coll) - 1, <<1>>)).warnings

    for n <- 4..byte_size(fixture()), rem(n, 5) == 4 do
      assert %FormatParser.Font{format: :woff2} = FormatParser.parse(binary_part(fixture(), 0, n))
    end

    assert FormatParser.parse(File.read!("priv/test-generated-ttf.woff")).format == :woff
  end

  test "Brotli WBITS header descriptors use LSB-first codes without claiming payload validity" do
    for {byte, bits} <- [
          {0, 16},
          {1, 17},
          {3, 18},
          {5, 19},
          {7, 20},
          {9, 21},
          {11, 22},
          {13, 23},
          {15, 24},
          {33, 10},
          {49, 11},
          {65, 12},
          {81, 13},
          {97, 14},
          {113, 15}
        ] do
      m = metadata(wrapper(<<1, 4>>, 1, "OTTO", <<>>, <<byte>>))
      assert m.woff2.compressed_data.window_bits == bits
      assert m.woff2.compressed_data.window_size == bsl(1, bits) - 16
      refute m.complete
    end

    m = metadata(wrapper(<<1, 4>>, 1, "OTTO", <<>>, <<17>>))
    assert :invalid_woff2_compressed_block in m.warnings
  end

  test "collection alternate 506 index encodings and aggregate reference cap" do
    directory =
      for index <- 0..506, into: <<>> do
        tag = index |> Integer.to_string() |> String.pad_leading(4, "0")
        <<63, tag::binary-4, 1>>
      end

    for bytes <- [<<255, 253>>, <<254, 0>>, <<253, 506::16>>] do
      collection = <<0x10000::32, 1, 1, "OTTO", bytes::binary>>
      m = metadata(wrapper(directory, 507, "ttcf", collection))
      assert [%{table_indices: [506]}] = m.woff2.collection.fonts
      refute {0, :invalid_woff2_collection_table_index} in m.warnings
    end

    font = <<253, 1024::16, "OTTO">> <> :binary.copy(<<0>>, 1024)
    collection = <<0x10000::32, 9>> <> :binary.copy(font, 9)
    m = metadata(wrapper(<<1, 4>>, 1, "ttcf", collection))
    assert {:invalid_or_limited_woff2_collection_font, 8} in m.warnings
    assert length(m.woff2.collection.fonts) == 8
    assert m.woff2.compressed_data == nil
  end

  test "stream size arithmetic does not wrap and seeded malformed headers/directories do not raise" do
    uint32_max = <<0x8F, 0xFF, 0xFF, 0xFF, 0x7F>>
    m = metadata(wrapper(<<1, uint32_max::binary, 5, uint32_max::binary>>, 2))
    assert {1, "name", :woff2_stream_size_overflow} in m.warnings
    assert m.woff2.totals.stream_table_bytes == 0xFFFFFFFF * 2

    :rand.seed(:exsss, {52, 33, 99})

    for n <- 0..128 do
      body = for _ <- 1..max(n, 1), into: <<>>, do: <<:rand.uniform(256) - 1>>
      assert %FormatParser.Font{format: :woff2} = FormatParser.parse("wOF2" <> body)
    end
  end
end
