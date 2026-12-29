defmodule FormatParser.ISOMetadataTest do
  use ExUnit.Case, async: true

  @sector 2048
  @pvd 16 * @sector

  defp fixture(name), do: File.read!("priv/test-iso-#{name}.iso")

  defp metadata(bytes) do
    assert %FormatParser.Archive{format: :iso, nature: :archive, intrinsics: result} =
             FormatParser.parse(bytes)

    result
  end

  defp patch(bytes, offset, replacement) do
    size = byte_size(replacement)
    <<before::binary-size(offset), _::binary-size(size), after_data::binary>> = bytes
    before <> replacement <> after_data
  end

  defp both32(value), do: <<value::little-32, value::big-32>>
  defp both16(value), do: <<value::little-16, value::big-16>>

  test "existing ISO fixture retains volume and primary/Joliet member metadata" do
    result = metadata(File.read!("priv/test.iso"))
    assert result.complete
    assert result.primary_volume.volume_identifier == "25_12_2024"
    assert result.primary_volume.volume_bytes == 1_110_016
    assert [%{name: "1MB.PNG", data_length: 1_048_576, kind: :file}] = result.entries
    assert result.joliet_volume.encoding == :joliet
    assert result.joliet_hierarchy.statistics.files == 1
    refute result.file_payloads_read
  end

  test "independent primary-only volume, identifiers, path-table mirrors and versioned nested names" do
    result = metadata(fixture("primary"))
    assert result.complete
    assert result.warnings == []
    primary = result.primary_volume
    assert primary.volume_identifier == "SYNTH_PRIMARY"
    assert primary.system_identifier == "SYNTHETIC_SYSTEM"
    assert primary.publisher_identifier == "SYNTHETIC_PUBLISHER"
    assert primary.preparer_identifier == "SYNTHETIC_PREPARER"
    assert primary.application_identifier == "FORMATPARSER_TEST"
    assert primary.logical_block_size == 2048
    assert primary.volume_space_size == 35
    assert primary.volume_bytes == 71_680
    assert primary.volume_set_size == 1
    assert primary.volume_sequence_number == 1
    assert primary.dates.expires == nil
    # ECMA-119 PVD creation field independently inspected at 16 * 2048 + 813.
    assert DateTime.compare(primary.dates.created.utc, ~U[2026-12-29 09:37:05Z]) == :eq
    assert result.joliet_volume == nil
    assert result.primary_hierarchy.path_tables.consistent

    assert [%{name: ".", parent_number: 1}, %{name: "SUB", parent_number: 1}] =
             result.primary_hierarchy.path_tables.copies.little.records

    assert result.primary_hierarchy.path_tables.copies.little.records ==
             result.primary_hierarchy.path_tables.copies.big.records

    assert [
             %{path: "HELLO.TXT", identifier: "HELLO.TXT;1", version: 1, data_length: 19},
             %{path: "SUB", kind: :directory},
             %{path: "SUB/NESTED.BIN", data_length: 12}
           ] = result.entries

    assert result.statistics.files == 2
    assert result.statistics.directories == 1
    assert result.statistics.file_bytes == 31
    assert Enum.all?(result.entries, &hd(&1.extents).in_bounds)
  end

  test "real Joliet and Rock Ridge Unicode, POSIX permissions, symlink and El Torito catalog" do
    result = metadata(fixture("rr-joliet"))
    assert result.complete
    assert result.primary_volume.volume_identifier == "SYNTH_RR_JOLIET"
    assert result.joliet_volume.joliet_level == 3
    assert result.primary_hierarchy.susp.skip_bytes == 0
    assert result.primary_hierarchy.root.rock_ridge.continuation_bytes == 237
    assert result.statistics.files == 4
    assert result.statistics.directories == 1
    assert result.statistics.symlinks == 2
    assert result.statistics.file_bytes == 4130
    assert result.joliet_hierarchy.statistics.symlinks == 0
    assert result.joliet_hierarchy.statistics.file_bytes == 4130

    assert Enum.any?(
             result.joliet_hierarchy.entries,
             &(&1.path == "sub/café.txt" and &1.data_length == 23)
           )

    plain = Enum.find(result.entries, &(&1.path == "plain.txt"))
    assert plain.rock_ridge.posix.permissions == 0o640
    assert plain.rock_ridge.posix.uid == 501
    link = Enum.find(result.entries, &(&1.path == "sub/link"))
    assert link.kind == :symlink
    assert link.rock_ridge.symlink == "../plain.txt"
    assert link.link_path_issues != []

    assert [
             %{
               catalog_lba: 33,
               validation: %{checksum_valid: true, platform: :x86},
               default_entry: %{
                 bootable: true,
                 media_type: :no_emulation,
                 image_lba: 34,
                 sector_count_512: 4,
                 declared_load_bytes: 2048,
                 load_extent_in_bounds: true
               }
             }
           ] = result.boot_catalogs

    refute result.boot_images_read
  end

  test "deep Rock Ridge CL relocation and CE long name are bounded and resolve exact logical paths" do
    result = metadata(fixture("rr-deep"))
    assert result.complete
    assert result.statistics.directories == 10
    assert result.statistics.relocated_directories == 1
    assert result.statistics.files == 2
    assert result.statistics.file_bytes == 45
    assert result.statistics.continuation_bytes_read > 237
    path = Enum.map_join(0..9, "/", &("dir" <> String.pad_leading(Integer.to_string(&1), 2, "0")))
    assert Enum.any?(result.entries, &(&1.path == path <> "/end.txt" and &1.data_length == 20))
    long = Enum.find(result.entries, &String.starts_with?(&1.name, "long-"))
    assert long.name == "long-" <> String.duplicate("x", 205) <> ".txt"
    assert long.rock_ridge.continuation_bytes > 0
    relocation = Enum.find(result.entries, &(&1.child_link_target != nil))
    assert relocation.rock_ridge.child_link_lba == 28
    assert relocation.child_link_target.extent_lba == 28
    assert relocation.child_link_target.extent.in_bounds
  end

  test "independent xorriso multi-extent file groups adjacent records in exact order" do
    result = metadata(fixture("multi-extent"))
    assert result.complete

    assert [
             %{
               path: "A.BIN",
               data_length: 2052,
               extent_count: 2,
               complete_extent_chain: true,
               extents: [%{lba: 33, data_length: 2048}, %{lba: 34, data_length: 4}]
             } = entry
           ] = result.entries

    assert result.statistics.multi_extent_files == 1
    assert length(entry.record_offsets) == 2
    [first, _] = entry.record_offsets
    corrupt = metadata(patch(fixture("multi-extent"), first + 10, both32(19)))
    refute corrupt.complete
    assert :invalid_iso_multi_extent_section_size in corrupt.warnings
    refute hd(corrupt.entries).complete_extent_chain
  end

  test "both-endian mismatches are rejected before volume or directory metadata is trusted" do
    bytes = fixture("primary")
    result = metadata(patch(bytes, @pvd + 80, <<1::little-32>>))
    refute result.complete
    assert result.primary_volume == nil
    assert :missing_valid_iso_primary_volume in result.warnings
    first = hd(metadata(bytes).entries)
    corrupt = metadata(patch(bytes, first.record_offset + 2, <<1::little-32>>))
    refute corrupt.complete
    assert :invalid_iso_directory_record_fields in corrupt.warnings
    assert corrupt.entries == []
  end

  test "path table parent ordering, mirror mismatch and untrusted extents are reported" do
    bytes = fixture("primary")
    tables = metadata(bytes).primary_hierarchy.path_tables
    [root, child] = tables.copies.little.records
    assert root.name == "."
    offset = tables.copies.little.offset + 10
    invalid = metadata(patch(bytes, offset + 6, <<2::little-16>>))
    refute invalid.complete
    assert :invalid_iso_path_table in invalid.warnings
    changed = metadata(patch(bytes, offset + 2, <<child.extent_lba + 1::little-32>>))
    refute changed.complete
    assert :iso_path_table_mismatch in changed.warnings
    assert changed.primary_hierarchy.path_tables.consistent == false
  end

  test "directory cycles and invalid dot records never trigger arbitrary extent traversal" do
    bytes = fixture("primary")
    model = metadata(bytes)
    directory = Enum.find(model.entries, &(&1.kind == :directory))
    root_lba = model.primary_volume.root.extent_lba
    result = metadata(patch(bytes, directory.record_offset + 2, both32(root_lba)))
    refute result.complete
    assert :iso_directory_cycle_or_alias in result.warnings
    assert result.statistics.directories_read == 1
    offset = root_lba * @sector
    result = metadata(patch(bytes, offset + 33, <<1>>))
    refute result.complete
    assert :invalid_iso_directory_dot_records in result.warnings
    assert result.entries == []
  end

  test "out-of-bounds file extent, external directory volume and boot checksum are explicit" do
    bytes = fixture("primary")
    model = metadata(bytes)
    first = hd(model.entries)
    result = metadata(patch(bytes, first.record_offset + 2, both32(0xFFFFFFFF)))
    refute result.complete
    assert :iso_file_extent_out_of_bounds in result.warnings
    assert hd(hd(result.entries).extents).in_bounds == false
    dir = Enum.find(model.entries, &(&1.kind == :directory))
    result = metadata(patch(bytes, dir.record_offset + 28, both16(2)))
    refute result.complete
    assert :iso_external_directory_volume in result.warnings
    assert result.statistics.directories_read == 1
    boot = fixture("rr-joliet")
    result = metadata(patch(boot, 33 * @sector + 28, <<0, 0>>))
    refute result.complete
    assert [%{valid: false}] = result.boot_catalogs
    assert :invalid_iso_boot_catalog in result.warnings
  end

  test "invalid directory lengths, truncated descriptor/image and arbitrary signature prefixes are bounded" do
    bytes = fixture("primary")
    model = metadata(bytes)
    first = hd(model.entries)
    result = metadata(patch(bytes, first.record_offset, <<1>>))
    refute result.complete
    assert :invalid_iso_directory_record_length in result.warnings

    for count <- [@pvd + 6, @pvd + 10, @pvd + 2048, @pvd + 4096, byte_size(bytes) - 1] do
      result = metadata(binary_part(bytes, 0, count))
      refute result.complete
      assert result.warnings != []
    end

    refute match?(%FormatParser.Archive{format: :iso}, FormatParser.parse(<<"CD001", 0::2048>>))
  end

  test "descriptor count cap and path-table size budget stop bounded metadata reads" do
    bytes = fixture("primary")
    descriptor = binary_part(bytes, @pvd, @sector)
    result = metadata(binary_part(bytes, 0, @pvd) <> :binary.copy(descriptor, 65))
    refute result.complete
    assert length(result.descriptors) == 64
    assert :iso_descriptor_limit in result.warnings
    result = metadata(patch(bytes, @pvd + 132, both32(1_048_577)))
    refute result.complete
    assert :iso_path_table_budget in result.warnings
  end
end
