defmodule FormatParser.Bzip2MetadataTest do
  use ExUnit.Case, async: true
  alias FormatParser.Archive.Bzip2Verify

  defp fixture(name), do: File.read!("priv/test-bzip2-#{name}.bz2")

  defp metadata(bytes) do
    assert %FormatParser.Archive{format: :bz2, nature: :archive, intrinsics: result} =
             FormatParser.parse(bytes)

    result
  end

  defp replace_bits(bytes, offset, width, replacement) do
    <<head::bitstring-size(offset), _::size(width), tail::bitstring>> = bytes
    <<head::bitstring, replacement::size(width), tail::bitstring>>
  end

  test "independent multilevel concatenated streams and exact non-byte-aligned block boundaries" do
    result = metadata(fixture("streams"))
    assert result.complete and result.integrity_verified
    assert result.warnings == []
    assert result.unparsed_bytes == 0
    assert result.statistics.stream_count == 3
    assert result.statistics.complete_streams == 3
    assert result.statistics.block_count == 3
    assert result.statistics.known_uncompressed_bytes == 168_811
    assert result.statistics.transformed_bytes == 159_011
    assert result.statistics.compressed_bytes == 1949
    assert result.statistics.verified_blocks == 3
    assert [first, second, empty] = result.streams
    assert first.block_size == 100_000
    assert first.stream_size == 1804
    assert first.uncompressed_size == 153_600
    assert first.combined_crc32 == 2_513_704_425
    assert first.combined_crc32_valid
    assert [a, b] = first.blocks
    assert a.offset_bits == 32
    assert a.next_bit == 7398
    # Independently inspected bit-aligned block and EOS signatures.
    assert b.offset_bits == 7398
    assert b.next_bit == 14_351
    assert first.trailer_offset_bits == 14_351
    assert a.uncompressed_size == 99_981
    assert b.uncompressed_size == 53_619
    assert a.bwt_size == 99_981
    assert a.crc32 == 0xE49508F3
    assert a.crc32_computed == 0xE49508F3
    assert b.crc32 == 0x5CFE040E
    assert b.crc32_computed == 0x5CFE040E
    assert a.original_pointer == 390
    assert a.alphabet_size == 256
    assert a.huffman_groups == 5
    assert a.selectors == 47
    assert first.padding_bits == 1
    assert second.offset == 1804
    assert second.block_size == 900_000
    assert second.stream_size == 131
    assert second.uncompressed_size == 15_211
    assert [c] = second.blocks
    assert c.bwt_size == 5411
    assert c.crc32_valid
    assert empty.offset == 1935
    assert empty.block_size == 500_000
    assert empty.blocks == []
    assert empty.combined_crc32 == 0
    assert empty.combined_crc32_valid
    refute Map.has_key?(a, :bwt)
    refute result.payload_extracted
  end

  test "known CRC-32/BZIP2 check and pure reverse BWT/RLE verifier" do
    result = metadata(fixture("check"))
    assert result.complete and result.integrity_verified

    assert [
             %{
               combined_crc32: 0xFC891918,
               uncompressed_size: 9,
               blocks: [%{crc32: 0xFC891918, crc32_computed: 0xFC891918, crc32_valid: true}]
             }
           ] = result.streams

    assert Bzip2Verify.verify("912345678", 0, 9) ==
             {:ok, %{uncompressed_size: 9, crc32_computed: 0xFC891918}}

    assert Bzip2Verify.verify("912345678", 0, 8) ==
             {:ok, %{uncompressed_size: 9, crc32_computed: nil}}

    assert Bzip2Verify.verify("AAAA", 0, 100) == :error
  end

  test "CRC corruption remains distinct from structural completion and combined declaration consistency" do
    bytes = fixture("streams")
    # Change just the declared CRC of the first block; Huffman data unchanged.
    corrupt = replace_bits(bytes, 32 + 48, 32, 0xE49508F2)
    result = metadata(corrupt)
    assert result.complete
    refute result.integrity_verified
    [first | remaining] = result.streams
    [corrupt_block | _] = first.blocks
    refute corrupt_block.crc32_valid
    refute first.combined_crc32_consistent
    assert first.combined_crc32_valid
    assert Enum.all?(remaining, & &1.combined_crc32_valid)
    assert :invalid_bzip2_block_crc in result.warnings
    assert :invalid_bzip2_declared_combined_crc in result.warnings
  end

  test "corrupt combined CRC is not accepted even if all individual block CRCs validate" do
    bytes = fixture("check")
    # Independent bit scan: EOS marker starts at bit 268.
    corrupt = replace_bits(bytes, 268 + 48, 32, 0xFC891919)

    result = metadata(corrupt)
    assert result.complete
    refute result.integrity_verified

    assert [
             %{
               combined_crc32_consistent: false,
               combined_crc32_valid: false,
               blocks: [%{crc32_valid: true}]
             }
           ] = result.streams

    assert :invalid_bzip2_combined_crc in result.warnings
  end

  test "legacy randomized flag is retained without claiming original size or CRC verification" do
    bytes = fixture("check")
    result = metadata(replace_bits(bytes, 32 + 48 + 32, 1, 1))
    assert result.complete
    refute result.integrity_verified

    assert [
             %{
               uncompressed_size: nil,
               combined_crc32_consistent: true,
               combined_crc32_valid: nil,
               blocks: [
                 %{
                   randomized: true,
                   uncompressed_size: nil,
                   crc32_valid: nil,
                   verification: :randomized_unsupported
                 }
               ]
             }
           ] = result.streams

    assert :unsupported_bzip2_randomized_verification in result.warnings
  end

  test "17 MiB expansion fixture counts size but does not expand beyond CRC budget" do
    result = metadata(fixture("expansion"))
    assert result.complete
    refute result.integrity_verified

    assert [
             %{
               combined_crc32_consistent: true,
               combined_crc32_valid: nil,
               uncompressed_size: 17_825_792,
               stream_size: 50,
               blocks: [
                 %{
                   bwt_size: 349_530,
                   crc32_valid: nil,
                   crc32_computed: nil,
                   verification: :output_budget
                 }
               ]
             }
           ] = result.streams

    assert result.statistics.known_uncompressed_bytes == 17 * 1024 * 1024
    assert :bzip2_crc_verification_budget in result.warnings
  end

  test "nonzero final pad bits are reported and exact following header is retained" do
    bytes = fixture("streams")
    [first | _] = metadata(bytes).streams
    result = metadata(replace_bits(bytes, first.end_bit, first.padding_bits, 1))
    assert result.complete
    assert length(result.streams) == 3
    assert :nonzero_bzip2_padding in result.warnings
    assert hd(result.streams).padding_value == 1
  end

  test "truncated prefixes and malformed block marker never scan for later signatures" do
    bytes = fixture("check")

    for length <- 3..(byte_size(bytes) - 1) do
      result = metadata(binary_part(bytes, 0, length))
      refute result.complete
      assert result.warnings != []
    end

    bad = replace_bits(bytes, 32, 48, 0)
    result = metadata(bad <> bytes)
    refute result.complete
    assert [%{blocks: [], stopped_at_bit: 32}] = result.streams
    assert :invalid_bzip2_marker in result.warnings
    result = metadata(bytes <> "x" <> bytes)
    refute result.complete
    assert result.statistics.stream_count == 1
    assert result.unparsed_bytes == 1 + byte_size(bytes)
  end

  test "invalid block size and bounded number of streams" do
    assert metadata("BZh0").warnings == [:invalid_bzip2_block_size]
    empty = <<66, 90, 104, 49, 23, 114, 69, 56, 80, 144, 0, 0, 0, 0>>
    result = metadata(:binary.copy(empty, 1025))
    assert result.statistics.stream_count == 1024
    assert result.unparsed_bytes == 14
    refute result.complete
    assert :bzip2_stream_limit in result.warnings
  end
end
