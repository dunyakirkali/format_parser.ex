defmodule FormatParser.ZstdMetadataTest do
  use ExUnit.Case, async: true
  alias FormatParser.Archive

  defp parse(bytes) do
    assert %Archive{format: :zstd, intrinsics: result} = FormatParser.parse(bytes)
    result
  end

  defp fixture(suffix), do: File.read!("priv/test-zstd-#{suffix}.zst")
  defp magic, do: <<0xFD2FB528::little-32>>

  defp raw(data),
    do: magic() <> <<32, byte_size(data), byte_size(data) * 8 + 1::little-24>> <> data

  defp skip(data), do: <<0x184D2A50::little-32, byte_size(data)::little-32, data::binary>>
  defp native?, do: Code.ensure_loaded?(:zstd)

  test "reference CLI raw frame with content size and checksum" do
    result = parse(fixture("raw"))
    assert result.complete
    assert result.payload_extracted == false
    assert [frame] = result.frames
    assert frame.single_segment
    assert frame.window_size == 35
    assert frame.content_size == 35
    assert frame.checksum == 0x34E25862
    assert [%{type: :raw, size: 35, stored_size: 35, data_offset: 9, last: true}] = frame.blocks
    assert result.statistics.declared_uncompressed_bytes == 35
    assert result.statistics.structural_uncompressed_bytes == 35
    assert result.statistics.blocks_by_type == %{raw: 1}
    assert frame.checksum_offset == 44

    if native?() do
      assert frame.verification == :verified
      assert frame.checksum_verified
      assert result.integrity_verified
    end
  end

  test "reference CLI multiblock compressed frame" do
    result = parse(fixture("multiblock"))
    assert result.complete
    assert [frame] = result.frames
    assert frame.content_size == 455_000
    assert frame.checksum == 0x8B862337
    assert frame.block_count == 4
    assert Enum.all?(frame.blocks, &(&1.type == :compressed))
    assert List.last(frame.blocks).last
    assert frame.end_offset == 97
    if native?(), do: assert(result.statistics.verified_uncompressed_bytes == 455_000)
  end

  test "unknown content size, no checksum and window descriptor" do
    result = parse(fixture("unknown-size"))
    assert result.complete
    assert [frame] = result.frames
    refute frame.single_segment
    assert frame.content_size == nil
    assert frame.checksum == nil
    assert frame.window_descriptor == %{exponent: 0, mantissa: 0, size: 1024}
    assert result.statistics.declared_uncompressed_bytes == nil
    if native?(), do: assert(frame.uncompressed_size == 35)
  end

  test "concatenation accepts leading and interleaved skippable frames" do
    result = parse(fixture("skippable"))
    assert result.complete
    assert Enum.map(result.frames, & &1.type) == [:skippable, :standard, :skippable, :standard]
    assert result.statistics.frame_count == 4
    assert result.statistics.skippable_frame_count == 2
    assert result.statistics.declared_uncompressed_bytes == 455_035
    assert hd(result.frames).payload_size == 7
    refute Map.has_key?(hd(result.frames), :payload)
    assert parse(skip(<<>>)).complete
  end

  test "terminal seekable footer checks sizes and optional digests" do
    bytes = fixture("seekable")
    result = parse(bytes)
    assert result.complete
    assert result.seek_table.valid
    assert result.seek_table.checksum_flag

    assert [
             %{offset: 0, compressed_size: 48, uncompressed_size: 35},
             %{
               offset: 48,
               compressed_size: 97,
               uncompressed_offset: 35,
               uncompressed_size: 455_000
             }
           ] = result.seek_table.entries

    if native?(), do: assert(result.seek_table.checksum_verified)
    offset = 48 + 97 + 8

    corrupted =
      binary_part(bytes, 0, offset) <>
        <<49::little-32>> <> binary_part(bytes, offset + 4, byte_size(bytes) - offset - 4)

    refute parse(corrupted).complete
    refute parse(corrupted).seek_table.valid
  end

  test "seekable table rejects reserved flags, count limits and mismatched checksum" do
    bytes = fixture("seekable")
    footer_offset = byte_size(bytes) - 9
    prefix = binary_part(bytes, 0, footer_offset)
    suffix = <<0x8F92EAB1::little-32>>

    assert parse(prefix <> <<2::little-32, 132>> <> suffix).seek_table.error ==
             :reserved_seek_table_flags

    assert parse(prefix <> <<1025::little-32, 128>> <> suffix).seek_table.error ==
             :seek_table_entry_limit

    assert parse(prefix <> <<1::little-32, 128>> <> suffix).seek_table.error ==
             :invalid_seek_table_size

    if native?() do
      checksum_offset = 48 + 97 + 8 + 8

      corrupted =
        binary_part(bytes, 0, checksum_offset) <>
          <<0::32>> <>
          binary_part(bytes, checksum_offset + 4, byte_size(bytes) - checksum_offset - 4)

      result = parse(corrupted)
      refute result.seek_table.valid
      refute result.seek_table.checksum_verified
      refute result.integrity_verified
    end
  end

  test "RLE size is logical rather than stored" do
    bytes = magic() <> <<32, 99, 99 * 8 + 3::little-24, ?a>>
    result = parse(bytes)
    assert result.complete
    assert [frame] = result.frames
    assert [%{type: :rle, stored_size: 1, decompressed_size: 99}] = frame.blocks
    if native?(), do: assert(frame.uncompressed_size == 99)
  end

  test "reference CLI dictionary frame records dictionary requirement without loading it" do
    result = parse(fixture("dictionary"))
    assert result.complete
    assert [frame] = result.frames
    assert frame.dictionary_id == 12_345
    assert frame.content_size == 7603
    assert frame.verification == :dictionary_required
    assert frame.checksum == 0xBE79D46A
    refute result.integrity_verified
  end

  test "empty frame and eight-byte content size encoding" do
    assert parse(raw(<<>>)).complete
    bytes = magic() <> <<224, 1::little-64, 9::little-24, ?x>>
    assert [frame] = parse(bytes).frames
    assert frame.content_size == 1
    assert frame.window_size == 1
    assert frame.header_size == 13
  end

  test "dictionary ID and two-byte FCS offset" do
    bytes = magic() <> <<97, 7, 0::little-16, 1::little-24>>
    assert [frame] = parse(bytes).frames
    assert frame.dictionary_id == 7
    assert frame.content_size == 256
    assert frame.verification == :dictionary_required
  end

  test "reserved bits, block types, oversize and truncated extents" do
    assert [:reserved_frame_flag] = parse(magic() <> <<8>>).warnings
    assert [:reserved_block_type] = parse(magic() <> <<32, 1, 7::little-24>>).warnings
    assert [:invalid_block_size] = parse(magic() <> <<32, 1, 17::little-24>>).warnings

    assert [:truncated_skippable_frame] =
             parse(<<0x184D2A50::little-32, 0xFFFFFFFF::little-32>>).warnings

    for n <- 4..(byte_size(fixture("raw")) - 1) do
      refute parse(binary_part(fixture("raw"), 0, n)).complete
    end

    assert [:unexpected_frame_magic] = parse(raw("x") <> "junk").warnings
  end

  test "frame and block budgets stop traversal deterministically" do
    result = parse(:binary.copy(skip(<<>>), 1025))
    assert result.statistics.frame_count == 1024
    assert result.warnings == [:zstd_frame_limit]
    bytes = magic() <> <<0, 0>> <> :binary.copy(<<0::little-24>>, 8192) <> <<1::little-24>>
    assert [:zstd_block_limit] = parse(bytes).warnings
  end

  test "large window or output budgets are reported without decoding" do
    result = parse(magic() <> <<0, 255, 1::little-24>>)
    assert [frame] = result.frames
    assert frame.window_size > 8 * 1024 * 1024
    assert frame.verification == :limit
    assert result.complete
    refute result.integrity_verified
  end

  test "corrupted content checksum fails verification where native decoder is available" do
    bytes = fixture("raw")
    result = parse(binary_part(bytes, 0, byte_size(bytes) - 4) <> <<0::32>>)

    if native?() do
      refute result.complete
      refute result.integrity_verified
      assert hd(result.frames).verification == :invalid
      assert :invalid_zstd_frame_content in result.warnings
    end
  end

  test "historical signature-only fixture remains recognized, without guessed frames" do
    result = parse(File.read!("priv/test.zst"))
    refute result.complete
    assert result.frames == []
  end
end
