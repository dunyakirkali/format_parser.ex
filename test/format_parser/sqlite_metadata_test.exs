defmodule FormatParser.SQLiteMetadataTest do
  use ExUnit.Case, async: true
  alias FormatParser.Data
  alias FormatParser.Data.{SQLiteHeader, SQLiteRecord}

  defp parse(bytes) do
    assert %Data{format: :sqlite3, intrinsics: result} = FormatParser.parse(bytes)
    result
  end

  defp fixture(name), do: File.read!("priv/test-sqlite-#{name}.sqlite3")

  defp patch(bytes, offset, replacement) do
    size = byte_size(replacement)

    binary_part(bytes, 0, offset) <>
      replacement <> binary_part(bytes, offset + size, byte_size(bytes) - offset - size)
  end

  defp u16(bytes, offset), do: :binary.decode_unsigned(binary_part(bytes, offset, 2))

  test "existing fixture header and sqlite_schema independently match SQLite" do
    result = parse(File.read!("priv/test.sqlite3"))
    assert result.complete
    assert result.header.page_size == 4096
    assert result.header.physical_page_count == 3
    assert result.header.declared_page_count_valid
    assert result.header.schema_format == 4
    assert result.header.encoding == :utf8
    assert result.header.journal_mode == :rollback
    assert result.header.sqlite_version == "3.43.2"

    assert [
             %{type: :table, name: "users", root_page: 2, sql_bytes: 96, ddl_kind: :table},
             %{
               type: :index,
               name: "sqlite_autoindex_users_1",
               root_page: 3,
               sql_present: false,
               internal: true
             }
           ] = result.schema.objects

    assert result.statistics.root_pages_by_type == %{table_leaf: 1, index_leaf: 1}
    assert result.application_records_read == false
    assert result.sql_executed == false
  end

  test "UTF16LE, incremental vacuum, freelist trunk and WITHOUT ROWID root" do
    result = parse(fixture("utf16le"))
    assert result.complete
    assert result.header.page_size == 512
    assert result.header.physical_page_count == 50
    assert result.header.encoding == :utf16le
    assert result.header.auto_vacuum == :incremental
    assert result.header.user_version == 42
    assert result.header.application_id == 123_456

    assert result.pointer_maps == %{
             present: true,
             first_page: 2,
             page_count: 1,
             entries_per_page: 102,
             page_interval: 103,
             contents_read: false
           }

    assert result.freelist.declared_page_count == 41
    assert result.freelist.page_count == 41
    assert [%{leaf_count: 40}] = result.freelist.trunks
    assert result.freelist.complete
    assert result.statistics.objects_by_type == %{table: 2, index: 2, trigger: 1, view: 1}

    assert [
             %{name: "café", sql_bytes: 146},
             %{name: "sqlite_autoindex_café_1"},
             %{name: "keyed", type: :table, root_btree: %{type: :index_leaf}} | _
           ] = result.schema.objects

    refute inspect(result, limit: :infinity, printable_limit: :infinity) =~
             "private synthetic row"

    refute inspect(result, limit: :infinity, printable_limit: :infinity) =~
             "not returned by parser"
  end

  test "UTF16BE schema interior/leaf traversal and long DDL overflow chain" do
    result = parse(fixture("utf16be"))
    assert result.complete
    assert result.header.encoding == :utf16be
    assert result.header.physical_page_count == 110
    assert result.schema.object_count == 77
    assert result.schema.schema_page_count == 27
    assert result.schema.overflow_page_count == 7
    assert result.schema.overflow_pages == Enum.to_list(3..9)
    assert [%{page: 1, type: :table_interior, cell_count: 25} | _] = result.schema.pages

    assert [%{name: "東京", type: :table, sql_bytes: 3694, root_page: 2} | _] =
             result.schema.objects

    assert Enum.map(result.schema.objects, & &1.rowid) == Enum.to_list(1..77)

    refute inspect(result, limit: :infinity, printable_limit: :infinity) =~
             String.duplicate("x", 100)
  end

  test "64KiB zero content offset and WAL-mode header without replay" do
    result = parse(fixture("65536"))
    assert result.complete
    assert result.header.raw_page_size == 1
    assert result.header.page_size == 65_536
    assert result.header.physical_page_count == 2
    assert result.header.journal_mode == :wal
    refute result.wal_replayed

    assert [%{name: "sample", root_page: 2, root_btree: %{type: :table_leaf, cell_count: 0}}] =
             result.schema.objects
  end

  test "empty database and virtual table with no physical root" do
    empty = parse(fixture("empty"))
    assert empty.complete
    assert empty.schema.objects == []
    assert empty.header.physical_page_count == 1
    result = parse(fixture("virtual"))
    assert result.complete
    assert result.header.auto_vacuum == :full
    assert result.statistics.schema_objects == 6
    assert result.statistics.root_pages == 5

    assert [%{name: "search", ddl_kind: :virtual_table, root_page: 0, root_btree: nil} | _] =
             result.schema.objects
  end

  test "stale declared page count is not trusted, valid mismatch warned" do
    bytes = File.read!("priv/test.sqlite3")
    stale = bytes |> patch(28, <<1::32>>) |> patch(92, <<0::32>>) |> parse()
    assert stale.complete
    refute stale.header.declared_page_count_valid
    assert stale.header.accessible_page_count == 3
    assert stale.schema.object_count == 2
    mismatch = bytes |> patch(28, <<1::32>>) |> parse()
    refute mismatch.complete
    assert :sqlite_declared_page_count_mismatch in mismatch.warnings
  end

  test "malformed header geometry and partial physical page" do
    bytes = File.read!("priv/test.sqlite3")
    assert parse("SQLite format 3").warnings == [:invalid_or_truncated_sqlite_header]
    assert parse(patch(bytes, 16, <<513::16>>)).warnings == [:invalid_sqlite_page_size]
    result = parse(binary_part(bytes, 0, byte_size(bytes) - 1))
    refute result.complete
    assert :sqlite_partial_page in result.warnings
    assert :sqlite_declared_page_count_mismatch in result.warnings
    assert :sqlite_invalid_or_reused_object_root in result.warnings

    for n <- [16, 99, 100, 101, 4095] do
      refute parse(binary_part(bytes, 0, n)).complete
    end
  end

  test "duplicate pointers, invalid b-tree type and oversized cell payload" do
    bytes = File.read!("priv/test.sqlite3")
    first = u16(bytes, 108)
    assert :sqlite_invalid_cell_pointer_array in parse(patch(bytes, 110, <<first::16>>)).warnings
    assert :sqlite_invalid_schema_btree_type in parse(patch(bytes, 100, <<10>>)).warnings
    assert :sqlite_schema_payload_limit in parse(patch(bytes, first, <<0xC0, 0x80, 1>>)).warnings
  end

  test "schema interior and overflow cycles are stopped" do
    bytes = fixture("utf16be")
    first = u16(bytes, 112)
    assert :sqlite_schema_page_reused in parse(patch(bytes, first, <<1::32>>)).warnings
    result = parse(patch(bytes, (3 - 1) * 512, <<3::32>>))
    refute result.complete
    assert :sqlite_invalid_overflow_or_limit in result.warnings
    assert result.schema.overflow_page_count <= 1
  end

  test "freelist cycle, duplicate leaf, and count mismatch reported" do
    bytes = fixture("utf16le")
    # Raw header: page size 512 at offset16, first freelist trunk 11 at offset32.
    trunk = 11
    offset = 5120
    corrupt = parse(patch(bytes, offset, <<trunk::32>>))
    assert :sqlite_invalid_freelist_or_limit in corrupt.warnings
    duplicate = parse(patch(bytes, offset + 8, <<trunk::32>>))
    assert :sqlite_invalid_freelist_or_limit in duplicate.warnings
    assert :sqlite_freelist_count_mismatch in parse(patch(bytes, 36, <<40::32>>)).warnings
  end

  test "pointer-map and pending-byte pages cannot be interpreted as schema or overflow" do
    {:ok, header} = SQLiteHeader.parse(fixture("utf16le"))
    assert SQLiteHeader.pointer_map?(header, 2)
    refute SQLiteHeader.valid_page?(header, 2)
    refute SQLiteHeader.valid_page?(header, header.pending_byte_page)

    assert SQLiteRecord.read_varint(<<0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF>>, 0) ==
             {:ok, 0xFFFFFFFFFFFFFFFF, 9}
  end
end
