defmodule FormatParser.SevenZipTest do
  use ExUnit.Case, async: true
  import Bitwise

  @signature <<"7z", 0xBC, 0xAF, 0x27, 0x1C>>

  defp fixture(name), do: File.read!("priv/test-7z-#{name}.7z")

  defp metadata(bytes) do
    assert %FormatParser.Archive{format: :"7z", nature: :archive, intrinsics: result} =
             FormatParser.parse(bytes)

    result
  end

  defp uint(value) when value < 128, do: <<value>>
  defp uint(value) when value < 16_384, do: <<bor(128, bsr(value, 8)), band(value, 255)>>
  defp uint(value), do: <<255, value::little-64>>

  defp prop(id, data), do: <<id, uint(byte_size(data))::binary, data::binary>>

  defp archive(header, payload \\ <<>>) do
    start =
      <<byte_size(payload)::little-64, byte_size(header)::little-64,
        :erlang.crc32(header)::little-32>>

    <<@signature::binary, 0, 4, :erlang.crc32(start)::little-32, start::binary, payload::binary,
      header::binary>>
  end

  defp file_header(count, props), do: <<1, 5, uint(count)::binary, props::binary, 0, 0>>

  test "independent plain solid archive streams, timestamps, Unicode, attributes and exact file sizes" do
    result = metadata(fixture("plain"))
    assert result.complete
    assert result.version == %{major: 0, minor: 4}
    assert result.start_header_crc_valid
    assert result.next_header_crc_valid
    assert result.header_encoding == :plain
    assert result.statistics.entry_count == 6
    assert result.statistics.directories == 2
    assert result.statistics.files == 4
    assert result.statistics.uncompressed_bytes == 6800
    assert result.statistics.compressed_bytes == 84
    assert result.statistics.solid

    assert [
             %{
               compressed_size: 84,
               uncompressed_size: 6800,
               coders: [%{method: :lzma2, dictionary_size: 8192}],
               substreams: substreams
             }
           ] = result.main_streams.folders

    assert Enum.map(substreams, & &1.size) == [1700, 3400, 1700]
    assert [%{offset: 32, size: 84, in_bounds: true}] = result.main_streams.packed_streams
    file = Enum.find(result.entries, &(&1.name == "original/alpha.txt"))
    assert file.crc32 == 0xBDF72D88
    assert file.compressed_size == nil
    assert file.folder_index == 0
    assert file.unix_mode == 0o100644
    assert file.modified_at == ~U[2024-12-24 11:30:00.000000Z]
    assert file.accessed_at == ~U[2024-12-24 11:30:00.000000Z]
    refute file.crc_verified
    refute result.file_payloads_read

    assert Enum.any?(
             result.entries,
             &(String.normalize(&1.name, :nfc) == "original/café.txt" and &1.size == 3400)
           )

    assert Enum.any?(
             result.entries,
             &(&1.name == "original/empty.txt" and &1.empty_file and &1.size == 0)
           )
  end

  test "real LZMA and LZMA2 encoded metadata headers match the plain inventory" do
    plain = metadata(fixture("plain"))

    for {name, method} <- [{"encoded", :lzma}, {"lzma2-header", :lzma2}] do
      result = metadata(fixture(name))
      assert result.complete
      assert result.header_encoding == :encoded
      assert result.metadata_header_decoded
      assert result.decoded_header_crc_valid
      assert result.entries == plain.entries
      assert result.statistics == plain.statistics
      assert [%{coders: [%{method: ^method}]}] = result.encoded_header_streams.folders
    end
  end

  test "independent encrypted data metadata and opaque encrypted headers" do
    plain = metadata(fixture("encrypted"))
    assert plain.complete
    assert plain.statistics.encrypted == 3

    assert [
             %{
               encrypted: true,
               bindings: [%{input: 1, output: 0}],
               coders: [%{method: :aes256, properties: nil}, %{method: :lzma2}]
             }
           ] = plain.main_streams.folders

    result = metadata(fixture("headers"))
    assert result.next_header_crc_valid
    assert result.headers_encrypted
    refute result.complete
    assert result.entries == []
    assert result.warnings == [:encrypted_7z_headers]
    assert [%{encrypted: true}] = result.encoded_header_streams.folders
    refute result.file_payloads_read
  end

  test "non-solid Copy files and Unix symlink descriptor without reading target" do
    result = metadata(fixture("links"))
    assert result.complete
    refute result.statistics.solid

    assert [
             %{name: "file", kind: :file, size: 6, compressed_size: 6, crc32: 0x363A3020},
             %{name: "link", kind: :symlink, size: 4, compressed_size: 4, crc32: 0x8C9F3610}
           ] = result.entries

    assert result.statistics.links == 1
    assert length(result.main_streams.folders) == 2
    refute result.file_payloads_read
  end

  test "empty archive, empty file flags, anti and UTF16 name paths remain inert" do
    assert metadata(archive(<<>>)).complete

    names =
      :unicode.characters_to_binary(
        "../unsafe" <> <<0>> <> "folder" <> <<0>>,
        :utf8,
        {:utf16, :little}
      )

    props =
      prop(14, <<0xC0>>) <>
        prop(15, <<0x80>>) <> prop(16, <<0x80>>) <> prop(17, <<0, names::binary>>)

    result = metadata(archive(file_header(2, props)))
    assert result.complete
    assert [first, second] = result.entries
    assert first.kind == :anti
    assert first.path_issues != []
    assert second.kind == :directory
  end

  test "external properties are descriptors and do not invent entries' names" do
    result = metadata(archive(file_header(1, prop(14, <<0x80>>) <> prop(17, <<1, 3>>))))
    refute result.complete
    assert [:external_7z_file_properties] = result.warnings
    assert [%{name: nil, kind: :directory}] = result.entries
    assert Enum.any?(result.file_properties, &(&1.id == 17 and &1.external))
  end

  test "start and next-header CRC corruption are stopped before any metadata is exposed" do
    bytes = fixture("plain")
    <<prefix::binary-size(8), crc, rest::binary>> = bytes
    corrupt = metadata(<<prefix::binary, bxor(crc, 1), rest::binary>>)
    assert corrupt.warnings == [:invalid_7z_start_crc]
    assert corrupt.entries == []
    last = :binary.last(bytes)
    head = binary_part(bytes, 0, byte_size(bytes) - 1)
    corrupt = metadata(<<head::binary, bxor(last, 1)>>)
    assert corrupt.warnings == [:invalid_7z_next_crc]
    refute corrupt.next_header_crc_valid
    assert corrupt.entries == []
  end

  test "encoded header CRC corruption and oversized declared header are opaque" do
    bytes = fixture("encoded")
    # Raw encoded NextHeader PackInfo places the metadata stream at 32 + 84.
    assert [%{offset: 116}] = metadata(bytes).encoded_header_streams.packed_streams
    <<head::binary-size(116), b, tail::binary>> = bytes
    corrupt = metadata(<<head::binary, bxor(b, 255), tail::binary>>)
    assert corrupt.next_header_crc_valid
    refute corrupt.complete
    assert corrupt.entries == []
    start = <<0::little-64, 2_097_153::little-64, 0::little-32>>

    oversized =
      metadata(<<@signature::binary, 0, 4, :erlang.crc32(start)::little-32, start::binary>>)

    assert oversized.warnings == [:seven_zip_header_size_limit]
  end

  test "bounded file and folder counts, malformed property vectors and uint prefixes" do
    for header <- [
          file_header(8193, <<>>),
          <<1, 4, 7, 11, 0xFF, 0xFF>>,
          file_header(1, prop(17, <<0, 0xD8>>)),
          file_header(1, prop(14, <<>>)),
          file_header(1, prop(14, <<0>>) <> prop(14, <<0>>))
        ] do
      result = metadata(archive(header))
      refute result.complete
      assert result.entries == []
    end
  end

  test "truncated archive prefixes and seeded checksum-valid random plain headers are safe" do
    for name <- ["plain", "encoded", "headers"],
        bytes = fixture(name),
        count <- 6..(byte_size(bytes) - 1) do
      assert is_map(metadata(binary_part(bytes, 0, count)))
    end

    :rand.seed(:exsss, {202, 7, 913})

    for _ <- 1..250 do
      body = :binary.list_to_bin(for _ <- 1..:rand.uniform(80), do: :rand.uniform(256) - 1)
      assert is_map(metadata(archive(<<1, body::binary>>)))
    end
  end
end
