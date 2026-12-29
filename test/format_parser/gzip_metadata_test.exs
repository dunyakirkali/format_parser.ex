defmodule FormatParser.GzipMetadataTest do
  use ExUnit.Case, async: true

  defp metadata(bytes) do
    assert %FormatParser.Archive{format: :gz, nature: :archive, intrinsics: result} =
             FormatParser.parse(bytes)

    result
  end

  defp fixture(name), do: File.read!("priv/test-#{name}.gz")

  defp patch(bytes, offset, replacement) do
    size = byte_size(replacement)
    <<before::binary-size(offset), _::binary-size(size), after_data::binary>> = bytes
    before <> replacement <> after_data
  end

  defp header(flags), do: <<0x1F, 0x8B, 8, flags, 0::32, 0, 3>>

  test "existing gzip fixture matches the declared original name, size, date and CRC" do
    result = metadata(File.read!("priv/test.gz"))
    assert result.complete and result.integrity_verified
    assert result.warnings == []

    assert [
             %{
               filename: "test_content.txt",
               os: :unix,
               method: :deflate,
               modified_at: ~U[2026-02-22 20:51:26Z],
               header_size: 27,
               compressed_size: 15,
               uncompressed_size: 13,
               trailer_offset: 42,
               member_size: 50,
               crc32: 0x275ADFBD,
               crc32_valid: true,
               isize_valid: true
             }
           ] = result.members

    refute result.payload_extracted
  end

  test "independent concatenated members with exact trailers, stored/fixed/dynamic data, FHCRC and Latin1 text" do
    result = metadata(fixture("gzip-members"))
    assert result.complete and result.integrity_verified
    assert result.padding_bytes == 7
    assert result.unparsed_bytes == 0
    assert result.statistics.member_count == 3
    assert result.statistics.uncompressed_bytes == 23_094
    assert result.statistics.compressed_bytes == 253
    assert [first, second, third] = result.members
    assert first.filename == "café.txt"
    assert first.comment == "Résumé"
    assert first.text
    assert first.header_crc_present and first.header_crc_valid
    assert first.modified_at == ~U[2023-11-14 22:13:20Z]
    assert first.compression_hint == :fastest_compression
    assert [%{id: "ZZ", length: 3, details: %{kind: :unknown}}] = first.extras
    assert first.member_size == 158
    assert first.header_size == 37
    assert first.trailer_offset == 150
    assert first.crc32 == 0x6BC6A81F
    assert first.uncompressed_size == 108
    assert first.deflate.blocks.stored == 1
    assert second.offset == 158
    assert second.member_size == 52
    assert second.crc32 == 0x7B974792
    assert second.uncompressed_size == 486
    assert second.deflate.blocks.fixed == 1
    assert second.modified_at == nil
    assert second.os == :ntfs
    assert second.compression_hint == :maximum_compression
    assert third.offset == 210
    assert third.member_size == 124
    assert third.crc32 == 0x05CB3EF5
    assert third.uncompressed_size == 22_500
    assert third.deflate.blocks.dynamic == 1
    assert Enum.all?(result.members, &(&1.crc32_valid and &1.isize_valid))
  end

  test "independently verified BGZF and canonical EOF marker" do
    result = metadata(fixture("gzip-bgzf"))
    assert result.complete and result.integrity_verified
    assert result.bgzf == %{valid_members: 3, all_members_bgzf: true, final_eof_marker: true}
    assert [first, second, eof] = result.members
    assert first.bgzf == %{declared_member_size: 87, valid: true, eof_marker: false}
    assert second.bgzf.declared_member_size == 56
    assert eof.bgzf == %{declared_member_size: 28, valid: true, eof_marker: true}
    assert eof.uncompressed_size == 0
    assert result.statistics.member_bytes == 171
  end

  test "BGZF size mismatch and absent EOF remain explicit descriptors" do
    bytes = fixture("gzip-bgzf")
    result = metadata(binary_part(bytes, 0, byte_size(bytes) - 28))
    assert result.complete
    assert result.bgzf.final_eof_marker == false
    assert :missing_bgzf_eof_marker in result.warnings
    result = metadata(patch(bytes, 16, <<0, 0>>))
    assert result.complete
    assert :invalid_bgzf_extent in result.warnings
    assert hd(result.members).bgzf.valid == false
  end

  test "checksum corruption and size mismatch retain structurally located following members" do
    bytes = fixture("gzip-members")
    # First member trailer location independently checked from gzip bytes.
    corrupt_crc = patch(bytes, 150, <<0::32>>)
    result = metadata(corrupt_crc)
    assert result.complete and not result.integrity_verified
    assert length(result.members) == 3
    assert :invalid_gzip_data_crc in result.warnings
    refute hd(result.members).crc32_valid
    assert Enum.all?(tl(result.members), & &1.crc32_valid)
    result = metadata(patch(bytes, 154, <<0::32>>))
    assert result.complete
    refute hd(result.members).isize_valid
    assert hd(result.members).crc32_valid
    assert :invalid_gzip_isize in result.warnings
  end

  test "header CRC, reserved flags and unsupported method stop before trusting payload boundaries" do
    bytes = fixture("gzip-members")
    # RFC 1952 optional header fields end at byte 35 (FHCRC follows).
    result = metadata(patch(bytes, 35, <<0, 0>>))
    refute result.complete
    assert [%{header_crc_valid: false, trailer_present: false}] = result.members
    assert :invalid_gzip_header_crc in result.warnings
    assert metadata(patch(bytes, 3, <<0x20>>)).warnings == [:reserved_gzip_header_flags]
    assert metadata(patch(bytes, 2, <<7>>)).warnings == [:unsupported_gzip_method]
  end

  test "optional field bounds, malformed Deflate and truncated trailer" do
    for {bytes, warning} <- [
          {header(4) <> <<20::little-16, 1, 2>>, :truncated_gzip_extra},
          {header(4) <> <<4::little-16, "ZZ", 3::little-16>>, :invalid_gzip_extra},
          {header(8) <> :binary.copy("a", 4097), :gzip_header_text_limit},
          {header(16) <> "unfinished", :truncated_gzip_header_text},
          {header(2) <> <<1>>, :truncated_gzip_header_crc},
          {header(0) <> <<7>>, :invalid_or_limited_gzip_deflate}
        ] do
      result = metadata(bytes)
      refute result.complete
      assert warning in result.warnings
      assert [%{trailer_present: false}] = result.members
    end

    bytes = File.read!("priv/test.gz")
    result = metadata(binary_part(bytes, 0, byte_size(bytes) - 1))
    assert [%{compressed_size: 15, trailer_present: false}] = result.members
    assert :truncated_gzip_trailer in result.warnings
  end

  test "high-expansion member size is structural and CRC verification is explicitly skipped" do
    result = metadata(fixture("gzip-expansion"))
    assert result.complete
    refute result.integrity_verified
    assert result.statistics.uncompressed_bytes == 17 * 1024 * 1024

    assert [
             %{
               crc32_valid: nil,
               crc32_computed: nil,
               isize_valid: true,
               verification: :output_budget
             }
           ] = result.members

    assert result.warnings == [:gzip_crc_verification_budget]
    refute result.payload_extracted
  end

  test "zero padding is tolerated without searching nonzero trailing data for member magic" do
    empty = :zlib.gzip(<<>>)
    result = metadata(empty <> <<0, 0>> <> empty <> <<0>>)
    assert result.complete
    assert result.statistics.member_count == 2
    assert result.padding_bytes == 3
    result = metadata(empty <> "x" <> empty)
    refute result.complete
    assert result.statistics.member_count == 1
    assert result.unparsed_bytes == 1 + byte_size(empty)
    assert :unexpected_gzip_trailing_bytes in result.warnings
  end

  test "every truncated prefix and seeded malformed header is safe" do
    bytes = fixture("gzip-members")

    for length <- 2..(byte_size(bytes) - 8),
        do: assert(is_map(metadata(binary_part(bytes, 0, length))))

    :rand.seed(:exsss, {1951, 1952, 203})

    for _ <- 1..200 do
      bytes = :binary.list_to_bin(for _ <- 1..:rand.uniform(60), do: :rand.uniform(256) - 1)
      assert is_map(metadata(<<0x1F, 0x8B, bytes::binary>>))
    end
  end

  test "bounded number of concatenated member descriptors" do
    member = :zlib.gzip(<<>>)
    result = metadata(:binary.copy(member, 8193))
    assert result.statistics.member_count == 8192
    assert result.unparsed_bytes == byte_size(member)
    refute result.complete
    assert :gzip_member_limit in result.warnings
  end
end
