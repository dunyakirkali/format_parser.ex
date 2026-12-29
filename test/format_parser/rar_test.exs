defmodule FormatParser.RARTest do
  use ExUnit.Case, async: true
  import Bitwise

  @rar4 <<"Rar!", 0x1A, 7, 0>>
  @rar5 <<"Rar!", 0x1A, 7, 1, 0>>

  defp metadata(bytes) do
    assert %FormatParser.Archive{format: :rar, nature: :archive, intrinsics: result} =
             FormatParser.parse(bytes)

    result
  end

  defp fixture(name), do: File.read!("priv/test-#{name}.rar")

  defp vint(n) when n < 128, do: <<n>>
  defp vint(n), do: <<bor(band(n, 127), 128), vint(bsr(n, 7))::binary>>

  defp block5(type, flags, fields, data \\ <<>>, extra \\ <<>>) do
    body =
      vint(type) <>
        vint(flags) <>
        if(band(flags, 1) != 0, do: vint(byte_size(extra)), else: <<>>) <>
        if(band(flags, 2) != 0, do: vint(byte_size(data)), else: <<>>) <>
        fields <> extra

    raw = vint(byte_size(body)) <> body
    <<:erlang.crc32(raw)::little-32, raw::binary, data::binary>>
  end

  defp block4(type, flags, body) do
    raw = <<type, flags::little-16, 7 + byte_size(body)::little-16, body::binary>>
    <<band(:erlang.crc32(raw), 65_535)::little-16, raw::binary>>
  end

  defp main5, do: block5(1, 0, <<0>>)
  defp end5, do: block5(5, 0, <<0>>)
  defp main4, do: block4(0x73, 0, <<0::48>>)
  defp end4, do: block4(0x7B, 0, <<>>)

  defp entry5(name, flags \\ 0, size \\ 3) do
    vint(flags) <> vint(size) <> vint(0o100644) <> <<0, 1>> <> vint(byte_size(name)) <> name
  end

  test "independently verified legacy stored file and directory" do
    result = metadata(fixture("rar4"))
    assert result.version == 4
    assert result.complete
    assert result.warnings == []
    assert [file, folder] = result.entries
    assert file.name == "example.txt"
    assert file.compressed_size == 24
    assert file.uncompressed_size == 24
    assert file.host_os == :unix
    assert file.crc32 == 0x24BE131B
    assert file.modified_at == ~N[2024-12-24 12:30:00]
    assert file.compression.method == :stored
    assert folder.kind == :directory
    assert result.statistics.files == 1
    assert result.statistics.directories == 1
    refute result.file_payloads_read
  end

  test "independent RAR5 solid archive, recovery, Unicode, links, BLAKE2, timestamps and comment" do
    result = metadata(fixture("rar5"))
    assert result.version == 5
    assert result.complete
    assert result.warnings == []
    assert result.archive.solid
    assert result.archive.recovery
    assert result.statistics.entry_count == 4
    assert result.statistics.files == 2
    assert result.statistics.links == 1
    assert result.statistics.directories == 1
    assert result.statistics.known_uncompressed_bytes == 8117
    assert result.statistics.compressed_bytes == 66
    link = Enum.find(result.entries, &(&1.kind == :symlink))
    assert link.redirection.target == "notes.txt"
    notes = Enum.find(result.entries, &(&1.name == "sample/notes.txt"))
    assert notes.compression.solid
    assert notes.compression.dictionary_size == 1_048_576
    assert notes.compressed_size == 26
    assert notes.uncompressed_size == 8100

    assert [
             %{details: %{kind: :hash, algorithm: :blake2sp, verified: false}},
             %{details: %{kind: :timestamps, nanoseconds: [0, _, 0]}}
           ] = notes.extras

    assert Enum.any?(result.entries, &(String.normalize(&1.name, :nfc) == "sample/café.txt"))
    assert Enum.any?(result.services, &(&1.name == "RR"))

    assert Enum.any?(
             result.blocks,
             &(Map.get(&1, :plaintext_comment) == "Original archive comment.")
           )
  end

  test "encrypted file metadata remains available and header encryption remains opaque" do
    result = metadata(fixture("rar5-encrypted"))
    assert result.complete
    assert [file] = result.entries
    assert file.encrypted
    assert result.statistics.encrypted == 1

    assert Enum.any?(
             file.extras,
             &match?(%{details: %{kind: :encryption, algorithm: :aes256}}, &1)
           )

    encrypted = metadata(fixture("rar5-headers-encrypted"))
    assert encrypted.headers_encrypted
    refute encrypted.complete
    assert encrypted.entries == []
    assert encrypted.encryption.algorithm == :aes256
    assert encrypted.unparsed_bytes > 0
    assert :encrypted_rar_headers in encrypted.warnings
  end

  test "real first volume reports declared file size and packed-part CRC without joining volumes" do
    result = metadata(fixture("rar5-volume"))
    assert result.complete
    assert result.archive.volume
    assert result.archive.volume_number == 0
    assert result.end.next_volume
    assert [file] = result.entries
    assert file.name == "synthetic.bin"
    assert file.uncompressed_size == 17_920
    assert file.compressed_size == 8023
    assert file.crc32 == 0x38100253
    assert file.crc_scope == :packed_part
    assert file.split_after
    refute file.split_before
    assert file.compression_ratio == nil
    assert result.statistics.compression_ratio == nil
  end

  test "RAR5 padded variable integers, unknown sizes, split volume and path risks" do
    entry = block5(2, 0x1A, entry5("../file", 8), "abc")
    result = metadata(@rar5 <> block5(1, 0, <<0x81, 0>>) <> entry <> block5(5, 0, <<1>>))
    assert result.complete
    assert result.archive.volume
    assert result.archive.volume_number == 0
    assert result.end.next_volume
    assert [file] = result.entries
    assert file.split_before and file.split_after
    assert file.crc_scope == :packed_part
    assert file.uncompressed_size == nil
    assert file.path_issues != []
    assert result.statistics.unknown_size_entries == 1
    assert result.statistics.split == 1
  end

  test "unknown blocks only traversed if skippable; trailing bytes remain opaque" do
    skip = block5(99, 6, <<>>, "xyz")
    result = metadata(@rar5 <> main5() <> skip <> end5() <> "tail")
    assert result.complete
    assert result.unparsed_bytes == 4
    assert Enum.map(result.blocks, & &1.type) == [:main, :unknown, :end]
    stopped = metadata(@rar5 <> main5() <> block5(99, 0, <<>>) <> end5())
    refute stopped.complete
    assert :unknown_rar_block in stopped.warnings
  end

  test "RAR4 Unicode delta name and 64-bit size fields" do
    name = <<"x", 0, 0, 0x80, 0xA9, 0x03>>

    body =
      <<0::little-32, 7::little-32, 3, 0::little-32, 0::little-32, 29, 0x30,
        byte_size(name)::little-16, 0o100644::little-32, 0::little-32, 1::little-32,
        name::binary>>

    result = metadata(@rar4 <> main4() <> block4(0x74, 0x8300, body) <> end4())
    assert result.complete
    assert [file] = result.entries
    assert file.name == "Ω"
    assert file.name_encoding == :rar_unicode
    assert file.uncompressed_size == 4_294_967_303
  end

  test "header CRC corruption and truncation do not expose unverified file metadata" do
    file = block5(2, 2, entry5("secret"), "abc")
    <<crc, rest::binary>> = file
    corrupt = metadata(@rar5 <> main5() <> <<bxor(crc, 1), rest::binary>> <> end5())
    assert corrupt.entries == []
    assert :invalid_rar_header_crc in corrupt.warnings
    short = metadata(@rar5 <> main5() <> binary_part(file, 0, byte_size(file) - 1))
    assert [entry] = short.entries
    refute entry.data_in_bounds
    assert :truncated_rar_data in short.warnings
    refute short.complete
  end

  test "invalid signature, malformed vint, undersized main, out-of-bounds extras and headers" do
    for data <- [<<"Rar!", 0x1A, 7>>, <<"Rar!", 0x1A, 7, 1>>, <<"Rar!", 0x1A, 7, 2, 0>>] do
      refute match?(%FormatParser.Archive{format: :rar}, FormatParser.parse(data))
    end

    for data <- [
          @rar5 <> <<0::32, 0x80, 0x80, 0x80, 0>>,
          @rar4 <> block4(0x73, 0, <<>>),
          @rar5 <> block5(2, 0, entry5("bad")),
          @rar5 <> <<0::32, 127>>
        ] do
      result = metadata(data)
      refute result.complete
      assert result.warnings != []
    end
  end

  test "all truncated prefixes of verified fixtures are safe" do
    for {name, signature} <- [{"rar4", 7}, {"rar5", 8}, {"rar5-headers-encrypted", 8}],
        bytes = fixture(name),
        count <- signature..(byte_size(bytes) - 1) do
      assert is_map(metadata(binary_part(bytes, 0, count)))
    end
  end

  test "seeded random checksum-valid header bodies remain bounded and safe" do
    :rand.seed(:exsss, {7, 42, 99})

    for _ <- 1..250 do
      body = :binary.list_to_bin(for _ <- 1..:rand.uniform(80), do: :rand.uniform(256) - 1)
      id = Enum.at([1, 2, 3, 4, 5, 99], :rand.uniform(6) - 1)
      assert is_map(metadata(@rar5 <> main5() <> block5(id, 0, body) <> end5()))
      id4 = Enum.at([0x74, 0x75, 0x78, 0x7A, 0x7B], :rand.uniform(5) - 1)

      assert is_map(
               metadata(
                 @rar4 <> main4() <> block4(id4, :rand.uniform(65_536) - 1, body) <> end4()
               )
             )
    end
  end

  test "bounded number of headers and extras" do
    block = block5(99, 4, <<>>)
    result = metadata(@rar5 <> main5() <> :binary.copy(block, 8192) <> end5())
    assert length(result.blocks) == 8192
    refute result.complete
    assert :rar_block_limit in result.warnings
    extras = :binary.copy(<<1, 99>>, 129)
    limited = metadata(@rar5 <> main5() <> block5(2, 1, entry5("x"), <<>>, extras) <> end5())
    assert [entry] = limited.entries
    assert length(entry.extras) == 128
    assert :rar_extra_limit in limited.warnings
  end
end
