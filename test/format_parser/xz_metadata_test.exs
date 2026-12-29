defmodule FormatParser.XZMetadataTest do
  use ExUnit.Case, async: true
  import Bitwise

  @magic <<0xFD, "7zXZ", 0>>

  defp fixture(name), do: File.read!("priv/test-xz-#{name}.xz")

  defp metadata(bytes) do
    assert %FormatParser.Archive{format: :xz, nature: :archive, intrinsics: result} =
             FormatParser.parse(bytes)

    result
  end

  defp patch(bytes, offset, replacement) do
    size = byte_size(replacement)
    <<before::binary-size(offset), _::binary-size(size), after_data::binary>> = bytes
    before <> replacement <> after_data
  end

  defp header(flags), do: <<@magic::binary, flags::binary, :erlang.crc32(flags)::little-32>>

  defp footer(flags, backward) do
    fields = <<backward::little-32, flags::binary>>
    <<:erlang.crc32(fields)::little-32, fields::binary, "YZ">>
  end

  defp index(body) do
    body = body <> :binary.copy(<<0>>, rem(4 - rem(byte_size(body), 4), 4))
    <<body::binary, :erlang.crc32(body)::little-32>>
  end

  defp archive(index_body) do
    flags = <<0, 0>>
    idx = index(index_body)
    header(flags) <> idx <> footer(flags, div(byte_size(idx), 4) - 1)
  end

  defp first_stream(bytes) do
    first = hd(metadata(bytes).streams)
    binary_part(bytes, 0, first.stream_size)
  end

  defp fix_crc(bytes, offset, length) do
    body = binary_part(bytes, offset, length)
    patch(bytes, offset + length, <<:erlang.crc32(body)::little-32>>)
  end

  test "independent multi-stream and multi-block metadata matches xz --robot listing" do
    result = metadata(fixture("streams"))
    assert result.complete
    refute result.integrity_verified
    assert result.padding_bytes == 16
    assert result.unparsed_prefix_bytes == 0
    assert result.statistics.stream_count == 4
    assert result.statistics.block_count == 6
    assert result.statistics.stream_bytes == 2608
    assert result.statistics.declared_uncompressed_bytes == 164_720
    assert result.statistics.integrity_checked_blocks == 5
    assert result.statistics.decoded_size_verified_blocks == 5
    assert result.first_header.check_type == :crc64
    assert result.first_header.header_crc_valid
    assert [multi, delta, bcj, empty] = result.streams
    assert multi.offset == 0
    assert multi.stream_size == 1376
    assert multi.padding_after == 4
    assert multi.record_count == 4
    assert multi.footer_crc_valid and multi.index_crc_valid and multi.header_crc_valid
    assert Enum.map(multi.blocks, & &1.offset) == [12, 344, 676, 1008]
    assert Enum.map(multi.blocks, & &1.compressed_size) == [307, 307, 307, 304]
    assert Enum.map(multi.blocks, & &1.uncompressed_size) == [32_768, 32_768, 32_768, 29_696]
    first = hd(multi.blocks)
    assert first.header_size == 16
    assert first.header_compressed_size == 307
    assert first.header_uncompressed_size == 32_768
    assert first.unpadded_size == 331
    assert first.padded_size == 332
    assert first.block_padding == 1
    assert first.check_hex == "950f9abc037bc812"
    assert first.check_computed == first.check_hex
    assert [%{method: :lzma2, dictionary_size: 8_388_608}] = first.filters
    assert delta.offset == 1380
    assert delta.padding_after == 8

    assert [
             %{
               compressed_size: 80,
               uncompressed_size: 30_720,
               check_valid: true,
               filters: [
                 %{method: :delta, delta_distance: 7},
                 %{method: :lzma2, dictionary_size: 65_536}
               ]
             }
           ] = delta.blocks

    assert bcj.offset == 1520

    assert [
             %{
               check_valid: nil,
               verification: :unsupported_filter,
               filters: [%{method: :x86, start_offset: 4096}, %{method: :lzma2}]
             }
           ] = bcj.blocks

    assert empty.offset == 2588
    assert empty.padding_after == 4
    assert empty.record_count == 0
    assert empty.blocks == []
    refute Map.has_key?(hd(first.filters), :properties)
    refute result.payload_extracted
  end

  test "CRC32, CRC64 and SHA256 checks are independently verified; no-check is distinguished" do
    result = metadata(fixture("checks"))
    assert result.complete
    refute result.integrity_verified
    assert result.statistics.declared_uncompressed_bytes == 36
    assert [crc32, crc64, sha, none] = result.streams
    assert [%{verification: :verified, check_valid: true, check_hex: "2639f4cb"}] = crc32.blocks

    assert [%{verification: :verified, check_valid: true, check_hex: "fa3919dfbbc95d99"}] =
             crc64.blocks

    assert [
             %{
               verification: :verified,
               check_valid: true,
               check_hex: "15e2b0d3c33891ebb0f1ef609ec419420c20e320ce94c65fbc8c3312448eb225"
             }
           ] = sha.blocks

    assert [%{verification: :no_check, check_valid: nil, decoded_size_valid: true, check_size: 0}] =
             none.blocks

    assert metadata(first_stream(fixture("checks"))).integrity_verified
  end

  test "output ceiling keeps an accurate declared size separate from verified decoded size" do
    result = metadata(fixture("expansion"))
    assert result.complete
    refute result.integrity_verified

    assert [
             %{
               blocks: [
                 %{uncompressed_size: 1_048_576, verification: :output_budget, check_valid: nil}
               ]
             }
           ] = result.streams

    assert result.statistics.decoded_size_verified_blocks == 0
    assert :xz_verification_output_budget in result.warnings
  end

  test "header, footer and index CRC failures stop without inventing block records" do
    bytes = first_stream(fixture("checks"))
    [stream] = metadata(bytes).streams

    for {offset, warning} <- [
          {8, :invalid_xz_header_crc},
          {stream.footer_offset, :invalid_xz_footer_crc},
          {stream.index_offset + stream.index_size - 4, :invalid_xz_index_crc}
        ] do
      corrupt = patch(bytes, offset, <<bxor(:binary.at(bytes, offset), 1)>>)
      result = metadata(corrupt)
      refute result.complete
      assert result.streams == []
      assert warning in result.warnings
    end
  end

  test "block CRC failure and nonzero block padding are not treated as verified data" do
    bytes = fixture("streams")
    [first | _] = metadata(bytes).streams
    block = hd(first.blocks)
    offset = block.offset + block.header_size - 4
    corrupt = metadata(patch(bytes, offset, <<bxor(:binary.at(bytes, offset), 1)>>))
    refute corrupt.complete
    assert :invalid_xz_block_header_crc in corrupt.warnings
    assert hd(hd(corrupt.streams).blocks).verification == :invalid_structure
    padding_offset = block.data_offset + block.compressed_size
    corrupt = metadata(patch(bytes, padding_offset, <<1>>))
    refute corrupt.complete
    assert :nonzero_xz_block_padding in corrupt.warnings
    assert hd(hd(corrupt.streams).blocks).check_valid == nil
  end

  test "corrupt data check or compressed data does not break index-derived later block locations" do
    bytes = fixture("streams")
    block = hd(hd(metadata(bytes).streams).blocks)

    corrupt =
      metadata(
        patch(bytes, block.check_offset, <<bxor(:binary.at(bytes, block.check_offset), 1)>>)
      )

    assert corrupt.complete
    refute corrupt.integrity_verified
    assert hd(hd(corrupt.streams).blocks).check_valid == false
    assert :invalid_xz_block_check in corrupt.warnings
    assert Enum.at(hd(corrupt.streams).blocks, 1).check_valid
    corrupt = metadata(patch(bytes, block.data_offset, <<255>>))
    assert corrupt.complete
    assert :invalid_or_unsupported_xz_block_data in corrupt.warnings
    assert Enum.at(hd(corrupt.streams).blocks, 1).check_valid
  end

  test "unknown check and filter IDs remain opaque; header/footer flags must match" do
    bytes = first_stream(fixture("checks"))
    [stream] = metadata(bytes).streams
    flags = <<0, 2>>
    modified = patch(bytes, 0, header(flags))
    modified = patch(modified, stream.footer_offset, footer(flags, stream.backward_size_raw))
    result = metadata(modified)
    assert result.complete

    assert [
             %{
               check_type: :unknown,
               check_size: 4,
               blocks: [%{check_valid: nil, verification: :unsupported_check}]
             }
           ] = result.streams

    assert :unsupported_xz_check in result.warnings
    mismatch = metadata(patch(bytes, 0, header(flags)))
    refute mismatch.complete
    assert :xz_stream_flags_or_extent_mismatch in mismatch.warnings

    block = hd(stream.blocks)
    # This original fixture's simple LZMA2 chain begins in header byte 2.
    modified =
      patch(bytes, block.offset + 2, <<0x22>>) |> fix_crc(block.offset, block.header_size - 4)

    result = metadata(modified)
    assert result.complete

    assert [
             %{
               blocks: [
                 %{verification: :unsupported_filter, filters: [%{method: :unknown, id: 0x22}]}
               ]
             }
           ] = result.streams
  end

  test "canonical VLI, record count, index extent and backward-size bounds" do
    for {body, warning} <- [
          {<<0, 0x80, 0>>, :invalid_xz_index_records},
          {<<0, 0x81, 0x40>>, :xz_block_limit},
          {<<0, 1, 0, 0>>, :invalid_xz_index_records},
          {<<0, 1, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F, 0>>,
           :xz_stream_flags_or_extent_mismatch},
          {<<0, 0, 1>>, :invalid_xz_index_records}
        ] do
      result = metadata(archive(body))
      refute result.complete
      assert warning in result.warnings
    end

    flags = <<0, 0>>
    oversized = metadata(header(flags) <> footer(flags, 1_048_576))
    assert oversized.warnings == [:xz_index_budget]
  end

  test "truncated archive prefixes, arbitrary trailing data and non-aligned zero padding are safe" do
    bytes = fixture("checks")

    for count <- 6..(byte_size(bytes) - 1),
        do: assert(is_map(metadata(binary_part(bytes, 0, count))))

    for tail <- [<<0>>, <<0, 0, 0>>, "garbage"] do
      result = metadata(bytes <> tail)
      refute result.complete
      assert result.warnings != []
    end
  end

  test "bounded number of backwards stream descriptors" do
    empty = archive(<<0, 0>>)
    result = metadata(:binary.copy(empty, 1025))
    assert result.statistics.stream_count == 1024
    assert result.unparsed_prefix_bytes == byte_size(empty)
    refute result.complete
    assert :xz_stream_limit in result.warnings
  end
end
