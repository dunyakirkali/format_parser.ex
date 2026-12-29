defmodule FormatParser.FeatherMetadataTest do
  use ExUnit.Case, async: true
  alias FormatParser.Data
  alias FormatParser.Data.FlatBuffer

  defp fixture(name), do: File.read!("priv/test-feather-#{name}.feather")

  defp parse(bytes) do
    assert %Data{format: :feather, intrinsics: result} = FormatParser.parse(bytes)
    result
  end

  defp patch(bytes, offset, replacement) do
    size = byte_size(replacement)

    binary_part(bytes, 0, offset) <>
      replacement <> binary_part(bytes, offset + size, byte_size(bytes) - offset - size)
  end

  defp root(bytes, result) do
    {:ok, table} =
      FlatBuffer.root(binary_part(bytes, result.metadata_offset, result.metadata_length))

    table
  end

  defp first_array(root) do
    {:ok, cols} = FlatBuffer.vector(root, 2, 4)
    {:ok, col} = FlatBuffer.element_table(cols, 0)
    {:ok, array} = FlatBuffer.table(col, 1)
    array
  end

  defp field_offset(table, index) do
    <<offset::little-16>> = binary_part(table.bytes, table.vtable + 4 + 2 * index, 2)
    table.pos + offset
  end

  test "basic independently verified file, rows, nulls and padded buffer extents" do
    result = parse(fixture("basic"))
    assert result.complete
    assert result.format_version == :v1
    assert result.internal_version == 2
    assert result.row_count == 3
    assert result.column_count == 2
    assert result.statistics.null_count == 2
    assert result.statistics.total_array_bytes == 72
    assert [id, label] = result.columns
    assert id.name == "id"
    assert id.values.physical_type == :int64
    assert id.values.offset == 8
    assert id.values.total_bytes == 32

    assert [
             %{kind: :validity, offset: 8, logical_bytes: 1, stored_bytes: 8},
             %{kind: :values, offset: 16, logical_bytes: 24, stored_bytes: 24}
           ] = id.values.buffers

    assert label.name == "label"
    assert label.logical_type.type == :utf8

    assert [
             %{kind: :validity, logical_bytes: 1, stored_bytes: 8},
             %{kind: :offsets, logical_bytes: 16, stored_bytes: 16},
             %{kind: :values, stored_bytes: 16, logical_bytes: nil}
           ] = label.values.buffers

    refute result.data_payloads_read
    refute result.records_extracted
    refute inspect(result) =~ "alpha"
  end

  test "empty table and Feather V2 retain distinct wire format recognition" do
    result = parse(fixture("empty"))
    assert result.complete
    assert result.row_count == 0
    assert result.column_count == 2
    assert result.statistics.null_count == 0
    assert result.statistics.total_array_bytes == 8

    assert %Data{format: :arrow, intrinsics: %{complete: true, statistics: %{row_count: 3}}} =
             FormatParser.parse(fixture("v2"))
  end

  test "official FlatBuffers-built description and opaque metadata validated by PyArrow" do
    result = parse(fixture("metadata"))
    assert result.complete
    assert result.description == "Synthetic description"
    assert result.description_bytes == 21
    assert result.user_metadata_bytes == 12

    assert [%{name: "sample", user_metadata_bytes: 7, values: %{physical_type: :int8, length: 3}}] =
             result.columns

    refute inspect(result) =~ "opaque"
  end

  test "malformed footer length, magic and FlatBuffer root" do
    bytes = fixture("basic")
    assert parse(File.read!("priv/test_v1.feather")).warnings == [:feather_truncated_file]

    assert parse(patch(bytes, byte_size(bytes) - 8, <<0xFFFFFFFF::little-32>>)).warnings == [
             :feather_metadata_limit
           ]

    assert parse(patch(bytes, byte_size(bytes) - 8, <<0::32>>)).warnings == [
             :feather_invalid_metadata_length
           ]

    assert parse(patch(bytes, byte_size(bytes) - 4, "FAIL")).warnings == [
             :feather_footer_magic_mismatch
           ]

    result = parse(bytes)
    refute parse(patch(bytes, result.metadata_offset, <<0xFFFFFFFF::little-32>>)).complete

    for n <- [4, 8, 12, 16, byte_size(bytes) - 1] do
      refute parse(binary_part(bytes, 0, n)).complete
    end
  end

  test "malformed array size and negative counts rejected before body access" do
    bytes = fixture("basic")
    result = parse(bytes)
    first = first_array(root(bytes, result))
    null_offset = result.metadata_offset + field_offset(first, 4)
    size_offset = result.metadata_offset + field_offset(first, 5)

    assert parse(patch(bytes, null_offset, <<4::little-64>>)).warnings == [
             :feather_array_extent_or_count
           ]

    assert parse(patch(bytes, size_offset, <<0x7FFFFFFFFFFFFFFF::little-64>>)).warnings == [
             :feather_array_extent_or_count
           ]

    short = parse(patch(bytes, size_offset, <<8::little-64>>))
    refute short.complete
    assert :feather_invalid_fixed_width_layout in short.warnings
    assert hd(short.columns).values.buffers == []
  end

  test "altered array bytes have no effect on metadata-only parser" do
    bytes = fixture("basic")
    result = parse(bytes)
    changed = patch(bytes, 8, :binary.copy(<<0xFF>>, result.metadata_offset - 8))
    assert parse(changed) == result
  end

  test "internal metadata version and aggregate row mismatch flagged" do
    bytes = fixture("basic")
    result = parse(bytes)
    table = root(bytes, result)
    version_offset = result.metadata_offset + field_offset(table, 3)
    rows_offset = result.metadata_offset + field_offset(table, 1)

    assert parse(patch(bytes, version_offset, <<99::little-32>>)).warnings == [
             :feather_unsupported_internal_version
           ]

    mismatch = parse(patch(bytes, rows_offset, <<4::little-64>>))
    refute mismatch.complete
    assert :feather_row_count_mismatch in mismatch.warnings
  end

  test "older internal version 1 uses unpadded buffer extents" do
    result = parse(fixture("legacy"))
    assert result.complete
    assert result.internal_version == 1
    assert result.metadata_offset == 7
    assert result.row_count == 3

    assert [
             %{
               name: "small",
               values: %{
                 offset: 4,
                 physical_type: :int8,
                 total_bytes: 3,
                 buffers: [%{kind: :values, logical_bytes: 3, stored_bytes: 3}]
               }
             }
           ] = result.columns
  end

  test "overlapping declared arrays are flagged without reading their content" do
    bytes = fixture("basic")
    result = parse(bytes)
    root = root(bytes, result)
    assert {:ok, vector} = FlatBuffer.vector(root, 2, 4)
    assert {:ok, column} = FlatBuffer.element_table(vector, 1)
    assert {:ok, array} = FlatBuffer.table(column, 1)
    changed = patch(bytes, result.metadata_offset + field_offset(array, 2), <<8::little-64>>)
    assert :feather_overlapping_arrays in parse(changed).warnings
  end

  test "ordered and unordered category levels remain descriptors, never values" do
    result = parse(fixture("category"))
    assert result.complete
    assert result.row_count == 4
    assert result.statistics.category_column_count == 2
    assert result.statistics.array_count == 4
    assert result.statistics.null_count == 2
    assert [ordered, unordered] = result.columns
    assert ordered.logical_type.type == :category
    assert ordered.logical_type.index_type == :int8
    assert ordered.logical_type.ordered
    assert ordered.logical_type.level_count == 3
    assert ordered.logical_type.levels.physical_type == :utf8
    assert unordered.logical_type.index_type == :int16
    refute unordered.logical_type.ordered
    assert unordered.logical_type.level_count == 2
    refute inspect(result) =~ "medium"
    refute inspect(result) =~ "blue"
  end

  test "primitive type coverage and large offset width match independent PyArrow" do
    result = parse(fixture("types"))
    assert result.complete
    assert result.row_count == 3
    assert result.column_count == 15
    assert result.statistics.null_count == 15
    types = Enum.map(result.columns, & &1.values.physical_type)

    assert types == [
             :bool,
             :int8,
             :uint8,
             :int16,
             :uint16,
             :int32,
             :uint32,
             :int64,
             :uint64,
             :float32,
             :float64,
             :utf8,
             :binary,
             :large_utf8,
             :large_binary
           ]

    assert List.last(result.columns).values.offset_width == 8
    assert hd(result.columns).values.bit_width == 1
    assert Enum.all?(result.columns, & &1.values.layout_valid)
  end

  test "date/time/timestamp descriptors match independent PyArrow" do
    result = parse(fixture("temporal"))
    assert result.complete
    assert result.row_count == 3
    assert result.column_count == 5
    assert result.statistics.null_count == 5
    assert [date, seconds, millis, utc, naive] = result.columns
    assert date.logical_type.type == :date32
    assert seconds.logical_type == %{type: :time, unit: :second, valid: true}
    assert millis.logical_type == %{type: :time, unit: :millisecond, valid: true}

    assert utc.logical_type == %{
             type: :timestamp,
             unit: :millisecond,
             timezone: "UTC",
             valid: true
           }

    assert naive.logical_type == %{
             type: :timestamp,
             unit: :microsecond,
             timezone: nil,
             valid: true
           }
  end
end
