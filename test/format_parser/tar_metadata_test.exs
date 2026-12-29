defmodule FormatParser.TarMetadataTest do
  use ExUnit.Case, async: true
  import Bitwise

  defp fixture(name), do: File.read!("priv/test-tar-#{name}.tar")

  defp metadata(bytes) do
    assert %FormatParser.Archive{format: :tar, nature: :archive, intrinsics: result} =
             FormatParser.parse(bytes)

    result
  end

  defp patch(bytes, offset, replacement) do
    size = byte_size(replacement)
    <<before::binary-size(offset), _::binary-size(size), after_data::binary>> = bytes
    before <> replacement <> after_data
  end

  defp number(value, width),
    do: String.pad_leading(Integer.to_string(value, 8), width - 1, "0") <> <<0>>

  defp checksum(header) do
    header = patch(header, 148, :binary.copy(" ", 8))
    sum = Enum.sum(:binary.bin_to_list(header))
    patch(header, 148, String.pad_leading(Integer.to_string(sum, 8), 6, "0") <> <<0, 32>>)
  end

  defp header(name, size, type \\ ?0) do
    first = binary_part(fixture("ustar"), 0, 512)

    first
    |> patch(0, name <> :binary.copy(<<0>>, 100 - byte_size(name)))
    |> patch(124, number(size, 12))
    |> patch(156, <<type>>)
    |> patch(345, <<0::1240>>)
    |> checksum()
  end

  defp member(name, data, type \\ ?0, size \\ nil) do
    header(name, size || byte_size(data), type) <>
      data <>
      :binary.copy(<<0>>, rem(512 - rem(byte_size(data), 512), 512))
  end

  defp pax_record(key, value), do: pax_length(key <> "=" <> value <> "\n", 1)

  defp pax_length(body, digits) do
    size = byte_size(body) + digits + 1
    actual = Integer.to_string(size)

    if byte_size(actual) == digits,
      do: actual <> " " <> body,
      else: pax_length(body, byte_size(actual))
  end

  test "existing archive includes AppleDouble regular entry and PAX fractional metadata" do
    result = metadata(File.read!("priv/test.tar"))
    assert result.complete
    assert result.warnings == []

    assert [
             %{name: "._test_content.txt", stored_size: 163},
             %{
               name: "test_content.txt",
               stored_size: 13,
               modified_time: %{nanoseconds: 823_714_465}
             }
           ] = result.entries

    assert [%{type: :pax_local}] = result.extensions
    refute result.file_payloads_read
  end

  test "independent USTAR prefix, mode, owner, link and special-file descriptors" do
    result = metadata(fixture("ustar"))
    assert result.complete
    assert result.statistics.entry_count == 7
    assert result.statistics.files == 2
    assert result.statistics.directories == 1
    assert result.statistics.symlinks == 1
    assert result.statistics.hardlinks == 1
    assert result.statistics.devices == 1
    assert result.statistics.unsafe_links == 1
    assert result.statistics.known_logical_bytes == 32
    assert [first, short, dir, link, hard, device, fifo] = result.entries
    assert first.name == String.duplicate("a", 120) <> "/example.txt"
    assert first.header_name == "example.txt"
    assert first.format_variant == :ustar
    assert first.permissions == 0o640
    assert first.uid == 123 and first.gid == 456
    assert first.uname == "synthetic" and first.gname == "sample"
    assert first.modified_at == ~U[2023-11-14 22:13:20Z]
    assert first.data_offset == 512
    assert first.header_checksum.kind == :unsigned
    assert short.logical_size == 12
    assert dir.type == :directory
    assert link.link_name == "../../outside" and link.link_path_issues != []
    assert hard.link_name == "short.txt"
    assert device.device_major == 1 and device.device_minor == 3
    assert fifo.type == :fifo
    refute result.payloads_extracted
  end

  test "independent GNU long names, links and signed base256 time and ownership" do
    result = metadata(fixture("gnu"))
    assert result.complete
    assert Enum.map(result.extensions, & &1.type) == [:gnu_long_name, :gnu_long_link]
    assert [file, link] = result.entries
    assert file.name == "long-name-" <> String.duplicate("n", 140)
    assert file.format_variant == :gnu
    assert file.uid == 1_073_741_824
    assert file.gid == 1_073_741_825
    assert file.numeric_encodings.uid == :base256
    assert file.numeric_encodings.gid == :base256
    assert file.numeric_encodings.mtime == :base256
    assert file.modified_at == ~U[1969-12-31 23:57:57Z]
    assert link.link_name == String.duplicate("x", 145)
  end

  test "PAX global/local overrides, UTF8 names, fractional times and opaque xattr descriptors" do
    result = metadata(fixture("pax"))
    assert result.complete
    assert Enum.map(result.extensions, & &1.type) == [:pax_global, :pax_local]
    assert [file, second, unsafe] = result.entries
    assert file.name == "café-" <> String.duplicate("x", 130) <> ".txt"
    assert file.name_encoding == :pax_utf8
    assert file.uid == 77
    assert second.uid == 42 and unsafe.uid == 42
    assert Enum.all?(result.entries, &(&1.gname == "global-group"))
    assert file.modified_time.nanoseconds == 123_456_789
    assert file.accessed_time.seconds == -1
    assert file.accessed_time.nanoseconds == 750_000_000
    assert unsafe.path_issues != []
    assert result.statistics.unsafe_paths == 1

    assert Enum.any?(
             List.last(result.extensions).details.records,
             &(&1.key == "SCHILY.xattr.user.sample" and &1.value == nil)
           )

    refute inspect(result, limit: :infinity, printable_limit: :infinity) =~
             "private-synthetic-value"
  end

  test "PAX deletions and local size overrides do not leak to subsequent entries" do
    bytes =
      member("global", pax_record("uid", "42") <> pax_record("gname", "global"), ?g) <>
        member(
          "local",
          pax_record("uid", "77") <> pax_record("gname", "") <> pax_record("size", "3"),
          ?x
        ) <>
        member("one", "abc", ?0, 1) <>
        member("two", <<>>) <>
        member("delete", pax_record("uid", "") <> pax_record("gname", ""), ?g) <>
        member("three", <<>>) <> <<0::8192>>

    result = metadata(bytes)
    assert result.complete
    assert [one, two, three] = result.entries
    assert one.uid == 77 and one.gname == "sample"
    assert one.header_size_value == 1 and one.archive_data_size == 3
    assert two.uid == 42 and two.gname == "global"
    assert three.uid == 123 and three.gname == "sample"
  end

  test "safe V7 detection and signed legacy checksum without false ustar/zero classification" do
    result = metadata(fixture("v7"))
    assert result.complete

    assert [
             %{
               format_variant: :v7,
               name: "café.txt",
               name_encoding: :latin1_fallback,
               header_checksum: %{kind: :signed_legacy, valid: true}
             }
           ] = result.entries

    refute match?(%FormatParser.Archive{format: :tar}, FormatParser.parse(<<0::8192>>))
    fake = <<0::2056, "ustarBAD", 0::2048>>
    refute match?(%FormatParser.Archive{format: :tar}, FormatParser.parse(fake))
  end

  test "old GNU sparse map extension and PAX 0.0, 0.1, 1.0 logical vs stored sizes" do
    result = metadata(fixture("sparse-old"))
    assert result.complete
    assert [entry] = result.entries
    assert entry.logical_size == 8192
    assert entry.stored_size == 3072
    assert entry.archive_data_offset == 1024
    assert entry.sparse.extension_blocks == 1
    assert entry.sparse.extent_count == 7
    assert entry.sparse.version == :old_gnu

    for {name, version, map_bytes} <- [
          {"sparse-00", {0, 0}, 0},
          {"sparse-01", {0, 1}, 0},
          {"sparse-10", {1, 0}, 512}
        ] do
      result = metadata(fixture(name))
      assert result.complete
      assert [entry] = result.entries
      assert entry.name == "hole.bin"
      assert entry.logical_size == 4096
      assert entry.stored_size == 1024
      assert entry.archive_data_size == 1024 + map_bytes
      assert entry.sparse.version == version
      assert entry.sparse.map_bytes == map_bytes
      assert entry.archive_data_offset == 1536
      assert entry.data_offset == 1536 + map_bytes

      assert entry.sparse.extents == [
               %{offset: 512, size: 512},
               %{offset: 2048, size: 512},
               %{offset: 4096, size: 0}
             ]
    end
  end

  test "checksum corruption and invalid sparse extension stop without trusting later members" do
    bytes = fixture("ustar")
    result = metadata(patch(bytes, 0, <<bxor(:binary.at(bytes, 0), 1)>>))
    refute result.complete
    assert result.entries == []
    assert :invalid_tar_header_checksum in result.warnings
    old = fixture("sparse-old")
    result = metadata(patch(old, 512 + 504, <<7>>))
    refute result.complete
    assert :invalid_or_truncated_gnu_sparse_extension in result.warnings
    assert result.entries == []
  end

  test "truncated data, one end marker, padding and nonzero trailing data are explicit" do
    bytes = member("one", "abc") <> <<0::8192>>
    truncated = metadata(binary_part(bytes, 0, 513))
    refute truncated.complete
    assert :truncated_tar_member_data in truncated.warnings
    assert [%{data_in_bounds: false}] = truncated.entries
    assert :missing_second_tar_end_block in metadata(binary_part(bytes, 0, 1536)).warnings
    result = metadata(patch(bytes, 515, <<1>>))
    assert result.complete
    assert :nonzero_tar_member_padding in result.warnings
    result = metadata(bytes <> "trailing")
    refute result.complete
    assert :unexpected_tar_trailing_bytes in result.warnings
    assert result.unparsed_bytes == 8
  end

  test "malformed numeric values, oversized metadata and invalid PAX length stop safely" do
    bad_num = header("number", 0) |> patch(124, <<128, 127, 0::80>>) |> checksum()
    result = metadata(bad_num <> <<0::8192>>)
    refute result.complete
    assert :invalid_tar_numeric_fields in result.warnings
    result = metadata(header("huge", 1_048_577, ?x))
    assert :tar_metadata_budget in result.warnings
    result = metadata(member("pax", "99 path=oops\n", ?x) <> <<0::8192>>)
    refute result.complete
    assert result.entries == []
    assert result.warnings != []
  end

  test "header traversal cap and truncated recognizable header prefixes remain safe" do
    bytes = :binary.copy(header("empty", 0), 8193) <> <<0::8192>>
    result = metadata(bytes)
    assert result.statistics.entry_count == 8192
    refute result.complete
    assert :tar_header_limit in result.warnings
    first = fixture("ustar")

    for count <- [265, 300, 511, 512, 520, 1023] do
      result = metadata(binary_part(first, 0, count))
      refute result.complete
      assert result.warnings != []
    end
  end
end
