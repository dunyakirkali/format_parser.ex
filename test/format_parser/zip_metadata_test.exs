defmodule FormatParser.ZIPMetadataTest do
  use ExUnit.Case, async: true

  defp fixture(name), do: File.read!("priv/test-generated-#{name}.zip")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp patch(data, offset, replacement) do
    size = byte_size(replacement)
    <<before::binary-size(offset), _::binary-size(size), rest::binary>> = data
    before <> replacement <> rest
  end

  defp entry(m, name), do: Enum.find(m.entries, &(&1.name == name))
  defp extra(id, bytes), do: <<id::little-16, byte_size(bytes)::little-16, bytes::binary>>

  # Independently construct records for malformed structural metadata tests.
  # Empty payloads have CRC zero; nothing is extracted by the test.
  defp local(name, extra \\ <<>>, flags \\ 0, method \\ 0) do
    <<"PK", 3, 4, 20::little-16, flags::little-16, method::little-16, 0::little-16,
      0x5821::little-16, 0::96, byte_size(name)::little-16, byte_size(extra)::little-16,
      name::binary, extra::binary>>
  end

  defp central(name, offset, extra \\ <<>>, flags \\ 0, method \\ 0, disk \\ 0) do
    <<"PK", 1, 2, 0x0314::little-16, 20::little-16, flags::little-16, method::little-16,
      0::little-16, 0x5821::little-16, 0::96, byte_size(name)::little-16,
      byte_size(extra)::little-16, 0::little-16, disk::little-16, 0::little-16,
      0x81A40000::little-32, offset::little-32, name::binary, extra::binary>>
  end

  defp eocd(count, size, offset, comment \\ <<>>, disk \\ 0, dir_disk \\ 0) do
    <<"PK", 5, 6, disk::little-16, dir_disk::little-16, count::little-16, count::little-16,
      size::little-32, offset::little-32, byte_size(comment)::little-16, comment::binary>>
  end

  defp archive(locals, centrals, count) do
    locals <> centrals <> eocd(count, byte_size(centrals), byte_size(locals))
  end

  test "existing ZIP matches independent zipinfo metadata without reading content" do
    m = metadata(File.read!("priv/test.zip"))
    assert m.complete and m.source == :central_directory
    refute m.payloads_read
    assert m.eocd.directory_offset == 91 and m.eocd.directory_size == 90
    assert m.entry_count == 1
    assert [e] = m.entries
    assert e.name == "tmp/test_content.txt"
    assert e.platform == :unix and e.method == :stored
    assert e.version_made_by.major == 3 and e.version_needed.major == 1
    assert e.size == 13 and e.compressed_size == 13
    assert e.crc32 == 0x275ADFBD and not e.crc_verified
    assert e.external_attributes.permissions == 0o644
    assert e.extra.extended_timestamps.modified == ~U[2026-02-22 20:51:26Z]
    assert e.extra.unix_uid_gid == %{uid: 502, gid: 0}
    assert e.local_header.valid and e.local_header.data_end == 91
  end

  test "Python-generated multi-method archive has inert Unicode, metadata, unsafe path and symlink inventory" do
    m = metadata(fixture("metadata"))
    assert m.eocd.comment == "Archive é"
    assert m.entry_count == 10
    assert m.totals.uncompressed_bytes == 650 and m.totals.compressed_bytes == 117
    assert m.totals.method_counts == %{0 => 7, 8 => 1, 12 => 1, 14 => 1}

    assert m.totals.file_count == 8 and m.totals.directory_count == 1 and
             m.totals.symlink_count == 1

    assert m.totals.unsafe_path_count == 2 and m.totals.duplicate_name_count == 1
    assert :unsafe_zip_entry_paths in m.warnings and :duplicate_zip_entry_name in m.warnings
    utf = entry(m, "folder/naïve.txt")
    assert utf.name_encoding == :utf8 and utf.comment == "éclair"
    assert utf.extra.unix_uid_gid == %{uid: 1000, gid: 1001}
    assert DateTime.to_unix(utf.extra.ntfs_timestamps.modified) == 1_709_210_000
    assert DateTime.to_unix(utf.extra.extended_timestamps.modified) == 1_709_210_000
    assert utf.local_header.valid
    assert Enum.any?(utf.extra.fields, &(&1.id == 0xCAFE and &1.type == :unknown))
    legacy = entry(m, "café.txt")
    assert legacy.name_encoding == :unicode_extra and legacy.comment == "legacyé"
    assert legacy.local_header.valid
    assert entry(m, "link").kind == :symlink
    assert :parent_segment in entry(m, "../unsafe.txt").path_issues
    assert :drive_or_stream_separator in entry(m, "C:/unsafe.txt").path_issues
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE LINK TARGET"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "OPAQUE EXTRA"
  end

  test "streamed ZIP32 and forced ZIP64 local headers use matching data descriptors" do
    m = metadata(fixture("stream"))
    assert m.complete
    assert [e] = m.entries
    assert e.flags.data_descriptor

    assert %{
             signature: true,
             zip64: false,
             length: 16,
             size: 500,
             compressed_size: 32,
             matches_central: true
           } =
             e.local_header.descriptor

    m = metadata(fixture("stream64"))
    assert m.complete and m.zip64
    assert [e] = m.entries
    assert e.local_header.zip64 and not e.zip64

    assert %{
             signature: true,
             zip64: true,
             length: 24,
             size: 500,
             compressed_size: 32,
             matches_central: true
           } =
             e.local_header.descriptor
  end

  test "unsigned data descriptor is checked at exact payload end" do
    file = fixture("stream")
    # Raw ZIP signature locations: descriptor 72, central directory 88, EOCD 144.
    <<before::binary-72, "PK", 7, 8, after_data::binary>> = file

    changed =
      patch(
        before <> after_data,
        156,
        <<84::little-32>>
      )

    [value] = metadata(changed).entries
    assert %{signature: false, length: 12, matches_central: true} = value.local_header.descriptor
  end

  test "ZIP64 EOCD, locator and conditional extra sizes match Python and unzip" do
    file = fixture("zip64")
    m = metadata(file)
    assert m.complete and m.zip64

    assert %{record_available: true, record_offset: 169, locator_offset: 225, total_disks: 1} =
             m.eocd.zip64

    assert m.eocd.directory_offset == 94 and m.eocd.directory_size == 75
    assert [e] = m.entries
    assert e.zip64_sizes and e.size == 1100 and e.compressed_size == 35
    assert e.local_header.valid
    assert e.extra.zip64.size == 1100

    # Legacy sentinel fields are resolved by the ZIP64 end record.
    changed =
      patch(
        file,
        253,
        <<0xFFFF::little-16, 0xFFFF::little-16, 0xFFFFFFFF::little-32, 0xFFFFFFFF::little-32>>
      )

    assert metadata(changed).complete
    assert metadata(changed).eocd.entry_count == 1
    bad = patch(file, 233, <<0xFFFFFFFFFFFFFFFF::little-64>>)
    assert :unavailable_or_invalid_zip64_eocd in metadata(bad).warnings
  end

  test "ZIP64 conditional offset/disk fields are bounded uint64 values, not allocations" do
    local = local("big")

    fields =
      extra(
        1,
        <<0xFFFFFFFFFFFFFFFF::little-64, 0xFFFFFFFFFFFFFFFF::little-64,
          0xFFFFFFFFFFFFFFFF::little-64, 0::little-32>>
      )

    cd =
      central("big", 0xFFFFFFFF, fields, 0, 8, 0xFFFF)
      |> patch(20, <<0xFFFFFFFF::little-32, 0xFFFFFFFF::little-32>>)

    m = metadata(archive(local, cd, 1))
    [e] = m.entries
    assert e.size == 0xFFFFFFFFFFFFFFFF and e.compressed_size == 0xFFFFFFFFFFFFFFFF
    assert e.local_offset == 0xFFFFFFFFFFFFFFFF
    assert e.disk_start == 0
    assert e.local_header.available == false
    assert m.totals.uncompressed_bytes == 0xFFFFFFFFFFFFFFFF
  end

  test "real encrypted archive and synthetic AES descriptor never expose bytes or verify content" do
    m = metadata(fixture("encrypted"))
    assert m.complete and m.totals.encrypted_count == 1
    assert [e] = m.entries
    assert e.flags.encrypted and e.method == :stored
    # Python zipfile directory inventory: plain.txt contains 27 bytes,
    # with a 12-byte traditional encryption header in its stored size.
    assert e.name == "plain.txt" and e.size == 27 and e.compressed_size == 39
    refute e.crc_verified

    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~
             "Original encrypted fixture"

    aes = extra(0x9901, <<2::little-16, "AE", 3, 8::little-16>>)
    local = local("encrypted", aes, 1, 99)
    cd = central("encrypted", 0, aes, 1, 99)
    [e] = metadata(archive(local, cd, 1)).entries

    assert e.extra.aes == %{
             version: 2,
             strength_bits: 256,
             actual_method_id: 8,
             actual_method: :deflate
           }

    assert e.flags.encrypted and e.crc_verified == false
  end

  test "empty and final split segment are recognized and no missing disk is accessed" do
    m = metadata(fixture("empty"))
    assert m.complete and m.entry_count == 0 and m.eocd.comment == "Empty archive"
    m = metadata(fixture("split"))
    assert m.eocd.split and m.eocd.disk == 1 and m.eocd.total_disks == 2
    assert m.eocd.directory_disk == 1
    assert [entry] = m.entries
    assert entry.name == "part.txt" and entry.size == 108_000
    assert entry.disk_start == 0
    assert entry.local_header == %{available: false, reason: :other_or_unknown_disk}
    assert :zip_split_archive in m.warnings
    first = <<"PK", 7, 8>> <> local("empty")
    assert metadata(first).split_marker == :spanned
    assert metadata(first).source == :local_headers
  end

  test "EOCD signature in a comment cannot replace a supported central directory" do
    file = fixture("stream")
    fake_offset = byte_size(file)
    fake = eocd(0, 0, fake_offset)
    changed = patch(file, 164, <<byte_size(fake)::little-16>>) <> fake
    m = metadata(changed)
    assert m.entry_count == 1 and m.eocd.comment_length == 22
    assert m.eocd.eocd_offset == 144
  end

  test "local name, CRC/size, descriptor and payload extent mismatches are diagnostic" do
    file = fixture("stream")
    changed = patch(file, 30, "X")
    [bad] = metadata(changed).entries
    assert :zip_local_name_mismatch in bad.warnings
    assert not bad.local_header.valid
    changed = patch(file, 76, <<1::little-32>>)
    [bad] = metadata(changed).entries
    assert :invalid_zip_data_descriptor in bad.warnings
    changed = patch(file, 108, <<0xFFFFFFFE::little-32>>)
    [bad] = metadata(changed).entries
    assert :invalid_zip_payload_extent in bad.warnings
  end

  test "overlapping local records do not return potentially embedded payload metadata" do
    file = fixture("stream")
    locals = binary_part(file, 0, 88)
    cd = binary_part(file, 88, 56)
    m = metadata(archive(locals, cd <> cd, 2))
    assert :overlapping_zip_local_extents in m.warnings
    assert length(m.entries) == 2

    assert Enum.all?(
             m.entries,
             &(&1.local_header == %{available: false, reason: :overlapping_zip_local_extent})
           )
  end

  test "invalid UTF-8, unsafe path spellings, mismatched Unicode CRC and malformed extra fields" do
    name = <<"\\", 0xFF, 0, "..">>
    malformed = <<0x5455::little-16, 0xFFFF::little-16, 1>>
    unicode = extra(0x7075, <<1, 0::little-32, "safe.txt">>)
    local = local(name, unicode <> malformed, 0x800)
    cd = central(name, 0, unicode <> malformed, 0x800)
    [e] = metadata(archive(local, cd, 1)).entries
    assert :invalid_zip_utf8 in e.warnings
    assert :zip_unicode_extra_crc_mismatch in e.warnings
    assert :truncated_zip_extra_field in e.warnings
    assert :absolute_path in e.path_issues and :nul in e.path_issues
    assert e.name_encoding == :cp437_fallback
  end

  test "archive extra and digital signature records are descriptors only" do
    l = local("signed")

    cd =
      <<"PK", 6, 8, 7::little-32, "PRIVATE">> <>
        central("signed", 0) <>
        <<"PK", 5, 5, 7::little-16, "PRIVATE">>

    m = metadata(archive(l, cd, 1))
    assert m.complete
    assert m.directory_records.archive_extra_data == %{length: 7}
    assert m.directory_records.digital_signature == %{length: 7, verified: false}
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE"
  end

  test "extra-field and declared entry limits remain bounded" do
    fields = for id <- 0xA000..0xA07F, into: <<>>, do: extra(id, <<>>)

    {locals, centrals, _} =
      Enum.reduce(0..129, {[], [], 0}, fn n, {ls, cs, offset} ->
        name = "file#{n}"
        l = local(name, fields)
        c = central(name, offset, fields)
        {[l | ls], [c | cs], offset + byte_size(l)}
      end)

    file =
      archive(
        IO.iodata_to_binary(Enum.reverse(locals)),
        IO.iodata_to_binary(Enum.reverse(centrals)),
        130
      )

    m = metadata(file)
    assert m.entry_count == 130
    assert Enum.sum(Enum.map(m.entries, &length(&1.extra.fields))) == 16_384
    assert Enum.sum(Enum.map(m.entries, &length(&1.local_header.extra.fields))) == 16_384
    assert :zip_extra_field_limit in List.last(m.entries).warnings

    f = fixture("stream")
    offset = metadata(f).eocd.eocd_offset
    m = metadata(patch(f, offset + 8, <<8193::little-16, 8193::little-16>>))
    assert :zip_entry_limit in m.warnings
  end

  test "local-only streaming, truncated prefixes and document package routing" do
    file = fixture("stream")
    partial = metadata(binary_part(file, 0, 88))
    assert partial.source == :local_headers
    assert :missing_or_invalid_zip_eocd in partial.warnings
    assert {0, :zip_streamed_entry_without_central_sizes} in partial.warnings
    assert hd(partial.entries).compressed_size == nil

    for n <- 4..byte_size(file) do
      assert %FormatParser.Archive{format: :zip} = FormatParser.parse(binary_part(file, 0, n))
    end

    assert FormatParser.parse(File.read!("priv/test.docx")).format == :docx
    assert FormatParser.parse(File.read!("priv/test-generated-metadata.xlsx")).format == :xlsx
    assert FormatParser.parse(File.read!("priv/test.epub")).format == :epub
  end
end
