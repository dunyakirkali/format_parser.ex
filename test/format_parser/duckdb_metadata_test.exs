defmodule FormatParser.DuckDBMetadataTest do
  use ExUnit.Case, async: true
  alias FormatParser.Data
  alias FormatParser.Data.{DuckDBChain, DuckDBHeader}

  defp parse(bytes) do
    assert %Data{format: :duckdb, intrinsics: result} = FormatParser.parse(bytes)
    result
  end

  defp fixture(name), do: File.read!("priv/test-duckdb-#{name}.duckdb")
  defp original, do: File.read!("priv/test.duckdb")

  defp patch(bytes, offset, replacement) do
    size = byte_size(replacement)

    binary_part(bytes, 0, offset) <>
      replacement <> binary_part(bytes, offset + size, byte_size(bytes) - offset - size)
  end

  # The v1.1 fixture geometry and modified checksums independently computed
  # from upstream DuckDB checksum format using Python struct.
  defp patch_block(bytes, block, offset, replacement, checksum) do
    start = 12_288 + block * 262_144
    payload = binary_part(bytes, start + 8, 262_136)
    payload = patch(payload, offset, replacement)
    patch(bytes, start, <<checksum::little-64, payload::binary>>)
  end

  test "original v1.1 fixture exact checkpoint, allocation and complete catalog" do
    result = parse(original())
    assert result.complete
    assert result.header.library_version == "v1.1.0"
    assert result.header.storage_version == 64
    assert result.header.block_allocation_size == 262_144
    assert result.header.physical_block_count == 19
    assert result.header.selected_header.iteration == 1
    assert result.freelist.free_count == 0
    assert result.freelist.shared_count == 17
    assert result.freelist.metadata_block_count == 2
    assert result.catalog_chain.subblock_size == 4088

    assert [
             %{block_id: 0, slot: 0, checksum_verified: true},
             %{block_id: 15, slot: 6, checksum_verified: true}
           ] = result.catalog_chain.subblocks

    assert result.catalog.declared_count == 20
    assert result.catalog.consumed_bytes == 4577

    tables =
      result.catalog.entries |> Enum.filter(&(&1.type == :table)) |> Map.new(&{&1.name, &1})

    assert map_size(tables) == 17
    assert tables["bank_failures"].row_count == 545
    assert length(tables["bank_failures"].columns) == 7
    assert tables["calendar"].row_count == 730
    assert tables["gold_vs_bitcoin"].row_count == 954
    assert tables["search_trends"].row_count == 49
    assert Enum.all?(Map.values(tables), & &1.metadata_pointer_valid)
    refute result.wal_replayed
    refute result.table_records_read
  end

  test "simple catalog retains schema, sequence, primitive table columns and row totals without data" do
    result = parse(fixture("simple"))
    assert result.complete

    assert [
             %{type: :schema, name: "main"},
             %{type: :schema, name: "project"},
             %{type: :sequence, name: "ids"},
             %{type: :table, name: "events", schema: "project", row_count: 2, columns: columns}
           ] = result.catalog.entries

    assert Enum.map(columns, & &1.name) == ["id", "label", "score"]
    assert Enum.map(columns, & &1.logical_type.name) == [:bigint, :varchar, :double]

    refute inspect(result, limit: :infinity, printable_limit: :infinity) =~
             "synthetic private row"
  end

  test "complex catalog returns bounded prefix and named partial view rather than guessing query layout" do
    result = parse(fixture("complex"))
    refute result.complete
    assert result.catalog.declared_count == 7

    assert [
             %{type: :schema},
             %{type: :schema},
             %{type: :type, name: "mood", complete: true},
             %{type: :table, name: "items", constraint_count: 2, complete: true},
             %{type: :view, name: "v", complete: false}
           ] = result.catalog.entries

    assert result.catalog.warnings != []
    assert result.catalog.consumed_bytes == 520
  end

  test "v1.4 16 KiB block geometry with actual free blocks" do
    result = parse(fixture("freelist"))
    assert result.complete
    assert result.header.storage_version == 67
    assert result.header.serialization_compatibility == 6
    assert result.header.block_allocation_size == 16_384
    assert result.header.physical_block_count == 7
    assert result.freelist.free_blocks == [1, 2]
    assert result.freelist.physical_free_count == 2
    assert result.catalog_chain.subblock_size == 248

    assert [%{type: :schema}, %{type: :table, name: "kept", row_count: 2000}] =
             result.catalog.entries
  end

  test "compacted checkpoint accounts for all absent declared blocks using freelist" do
    result = parse(fixture("new"))
    assert result.complete
    assert result.header.block_count == 18
    assert result.header.physical_block_count == 2
    assert result.header.iteration == 3

    assert result.truncated_free_tail == %{
             declared_not_physical: 16,
             accounted_for_by_free_blocks: 16,
             complete: true,
             warnings: []
           }

    assert result.freelist.absent_free_count == 16
    assert result.freelist.physical_free_count == 0

    assert [%{type: :schema}, %{type: :table, name: "items", row_count: 1000}] =
             result.catalog.entries
  end

  test "encrypted and empty checkpoint descriptors" do
    encrypted = parse(fixture("encrypted"))
    refute encrypted.complete
    assert encrypted.header.encrypted
    assert encrypted.header.encryption.cipher == :aes_gcm
    assert encrypted.header.encryption.key_length_bytes == 32
    assert encrypted.header.selected_header == nil
    assert encrypted.catalog == nil
    assert encrypted.warnings == [:duckdb_encrypted_headers]
    empty = parse(fixture("empty"))
    assert empty.complete
    assert empty.header.block_count == 0
    assert empty.catalog.entries == []
    refute empty.freelist.present
  end

  test "corrupt metadata checksum and cycles, out-of-bounds slots and unallocated pointers" do
    bytes = original()
    bad = parse(patch(bytes, 12_288 + 8, <<255>>))
    assert :duckdb_metadata_block_checksum in bad.warnings
    cycle = parse(patch_block(bytes, 0, 0, <<0::little-64>>, 0xEABCDFA19F4A4D85))
    assert :duckdb_metadata_cycle in cycle.warnings
    out = parse(patch_block(bytes, 0, 0, <<0x4000000000000000::little-64>>, 0xAABCDFA19F4A4D85))
    assert :duckdb_metadata_pointer_out_of_bounds in out.warnings
    unallocated = parse(patch_block(bytes, 0, 0, <<1::little-64>>, 0x55E498CC83AEA83C))
    assert :duckdb_unallocated_metadata_pointer in unallocated.warnings
  end

  test "malformed allocation count stops before catalog traversal" do
    bytes = original()
    # Free-list is physical block 15 slot 32, first eight payload bytes follow link.
    result =
      parse(
        patch_block(
          bytes,
          15,
          32 * 4088 + 8,
          <<0xFFFFFFFFFFFFFFFF::little-64>>,
          0x0E803E4E7BF9D98E
        )
      )

    refute result.complete
    assert :duckdb_allocation_limit_or_truncated in result.warnings
    assert :duckdb_catalog_allocation_unavailable in result.warnings
    assert result.catalog.entries == []
  end

  test "metadata chain never follows packed pointer outside physical/declared block range" do
    bytes = original()
    {:ok, header} = DuckDBHeader.parse(bytes)

    assert {:error, :duckdb_metadata_pointer_out_of_bounds, %{subblock_count: 0}} =
             DuckDBChain.read(bytes, header, 19)

    assert {:error, :duckdb_unallocated_metadata_pointer, %{subblock_count: 0}} =
             DuckDBChain.read(bytes, header, 0, %{0 => 1})

    assert DuckDBChain.pointer(0xFFFFFFFFFFFFFFFF) == nil
  end

  test "signature-only recognition and truncated headers remain incomplete" do
    bytes = original()
    assert parse(<<0::64, "DUCK">>).warnings == [:duckdb_signature]

    for n <- [20, 100, 4095, 4096, 8192, 12_288, byte_size(bytes) - 1] do
      refute parse(binary_part(bytes, 0, n)).complete
    end
  end
end
