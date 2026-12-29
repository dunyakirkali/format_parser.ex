defmodule FormatParser.ParquetMetadataTest do
  use ExUnit.Case, async: true
  alias FormatParser.Data
  alias FormatParser.Data.{ParquetRows, ParquetSchema}

  defp parse(bytes) do
    assert %Data{format: :pqt, intrinsics: result} = FormatParser.parse(bytes)
    result
  end

  defp fixture(name), do: File.read!("priv/test-parquet-#{name}.pqt")

  defp wrap(footer, magic \\ "PAR1"),
    do: magic <> footer <> <<byte_size(footer)::little-32>> <> magic

  test "existing DuckDB parquet fixture agrees with pyarrow" do
    result = parse(File.read!("priv/test.pqt"))
    assert result.complete
    assert result.created_by == "DuckDB"
    assert result.version == 1
    assert result.num_rows == 32
    assert result.footer_size == 986
    assert result.schema.root_name == "duckdb_schema"
    assert result.statistics.leaf_column_count == 12
    assert result.statistics.row_group_count == 1

    assert [
             %{
               name: "model",
               physical_type: :byte_array,
               converted_type: :utf8,
               logical_type: nil
             }
             | _
           ] =
             result.schema.leaf_columns

    assert [%{schema_match: true, num_rows: 32, column_count: 12}] = result.row_groups
  end

  test "nested schema, logical types, field IDs, levels and multiple row groups" do
    result = parse(fixture("nested"))
    assert result.complete
    assert result.version == 2
    assert result.num_rows == 7
    assert result.footer_size == 3577
    assert result.statistics.leaf_column_count == 7
    assert result.statistics.row_group_count == 3
    assert Enum.map(result.row_groups, & &1.num_rows) == [3, 3, 1]
    leaves = result.schema.leaf_columns
    assert [id, name, time, price, flag, score, bytes] = leaves
    assert id.field_id == 17
    assert id.repetition == :required
    assert id.max_definition_level == 0
    assert name.logical_type.type == :string

    assert time.logical_type == %{
             type: :timestamp,
             parameters: %{adjusted_to_utc: true, unit: :micros}
           }

    assert price.logical_type == %{type: :decimal, parameters: %{scale: 2, precision: 8}}
    assert flag.path == ["nested", "list", "element", "flag"]
    assert flag.max_repetition_level == 1
    assert score.max_definition_level == 4
    assert bytes.type_length == 4
    assert Enum.all?(result.row_groups, & &1.schema_match)
  end

  test "column codecs, encodings, sorting, index offsets and privacy-conscious metadata" do
    result = parse(fixture("nested"))
    assert result.data_pages_read == false
    assert result.records_extracted == false
    assert result.statistics.codecs == %{snappy: 3, zstd: 6, gzip: 3, brotli: 3, uncompressed: 6}
    group = hd(result.row_groups)

    assert [%{column_index: 0, descending: false, nulls_first: false, valid: true}] =
             group.sorting_columns

    assert Enum.all?(group.columns, &(&1.offset_index.in_bounds and &1.column_index.in_bounds))
    name = Enum.at(group.columns, 1).metadata
    assert name.codec == :zstd
    assert name.num_values == 3
    assert name.statistics.null_count == 1
    assert name.statistics.min_value == %{byte_length: 5}
    assert name.statistics.max_value == %{byte_length: 5}
    assert name.data_extent.in_bounds

    assert Enum.any?(
             result.key_value_metadata,
             &(&1.key == "purpose" and &1.value == %{byte_length: 26})
           )

    refute inspect(result, limit: :infinity, printable_limit: :infinity) =~
             "not returned by parser"

    refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ "row-0"
  end

  test "zero-row group uses absent data page offsets, not false corruption" do
    result = parse(fixture("empty"))
    assert result.complete
    assert result.num_rows == 0
    assert result.statistics.leaf_column_count == 7
    assert result.statistics.row_group_rows == 0
    assert [group] = result.row_groups
    assert length(group.columns) == 7
    assert Enum.all?(group.columns, &(&1.metadata.num_values == 0))
    assert Enum.all?(group.columns, &(&1.metadata.statistics == nil))
    assert Enum.any?(group.columns, &is_nil(&1.metadata.data_extent))
  end

  test "external column references remain inert, no local extent assumption" do
    result = parse(fixture("external"))
    assert result.complete
    assert result.statistics.external_column_chunk_count == 21

    assert Enum.map(result.row_groups, &length(&1.columns)) == [7, 7, 7]
    columns = Enum.flat_map(result.row_groups, & &1.columns)

    assert Enum.all?(
             columns,
             &(&1.location == :external and &1.file_path == "../not-read.parquet")
           )

    assert Enum.all?(columns, &is_nil(&1.metadata.data_extent.in_bounds))
  end

  test "signed plaintext footer and encrypted column descriptors" do
    result = parse(fixture("signed"))
    assert result.complete
    refute result.encrypted_footer
    assert result.footer_signature_bytes == 28
    assert result.footer_signature_verified == nil
    assert result.encryption.algorithm == :aes_gcm_v1
    assert result.num_rows == 2
    assert result.statistics.encrypted_column_chunk_count == 1
    assert [_, encrypted] = hd(result.row_groups).columns
    assert encrypted.encrypted
    assert encrypted.encryption.key == :column
    assert encrypted.encrypted_metadata.byte_length > 0
    assert encrypted.metadata.statistics == nil
  end

  test "PARE encrypted footer crypto descriptor and exact encrypted module boundary" do
    bytes = fixture("encrypted")
    result = parse(bytes)
    refute result.complete
    assert result.encrypted_footer
    assert result.warnings == [:encrypted_parquet_footer]
    assert result.encryption.algorithm == :aes_gcm_v1
    # Independent Apache Thrift CompactProtocol footer walk and framing length.
    assert result.footer_offset == 341
    assert result.footer_size == 1041
    assert result.crypto_metadata_bytes == 244
    assert result.encrypted_metadata_bytes == 797
    assert result.encrypted_ciphertext_bytes == 765
    refute Map.has_key?(result, :schema)
    refute Map.has_key?(result, :num_rows)
    off = 585

    corrupt =
      binary_part(bytes, 0, off) <>
        <<0::32>> <> binary_part(bytes, off + 4, byte_size(bytes) - off - 4)

    assert parse(corrupt).warnings == [:invalid_encrypted_parquet_footer]
  end

  test "signature-only detection, wrong footer magic/size and truncated compact stream" do
    assert parse("PAR1").warnings == [:truncated_parquet_footer]
    assert parse("PAR1" <> <<0::32>> <> "PARE").warnings == [:parquet_magic_mismatch]
    assert parse("PAR1" <> <<0::32>> <> "PAR1").warnings == [:invalid_parquet_footer_size]

    assert parse("PAR1" <> <<0xFFFFFFFF::little-32>> <> "PAR1").warnings == [
             :parquet_footer_limit
           ]

    assert parse(wrap(<<0x15, 0x80>>)).warnings == [:thrift_truncated]
    assert parse(wrap(<<0>>)).warnings == [:parquet_schema_limit_or_invalid]
    bytes = fixture("nested")

    for n <- [4, 5, 11, 12, 100, byte_size(bytes) - 1] do
      refute parse(binary_part(bytes, 0, n)).complete
    end
  end

  test "bounded schema rejects truncated groups, duplicates and extreme depth/count" do
    root = %{4 => "schema", 5 => 2}
    leaf = %{1 => 1, 3 => 1, 4 => "leaf"}
    assert {:error, _} = ParquetSchema.parse([root, leaf])
    assert {:error, :duplicate_schema_path} = ParquetSchema.parse([root, leaf, leaf])
    assert {:error, _} = ParquetSchema.parse([%{root | 5 => 0}, leaf])

    assert {:error, _} =
             ParquetSchema.parse(
               [%{root | 5 => 1} | List.duplicate(%{3 => 1, 4 => "x", 5 => 1}, 34)] ++ [leaf]
             )

    assert {:error, :parquet_schema_limit_or_invalid} =
             ParquetSchema.parse(List.duplicate(leaf, 4097))
  end

  test "row group validates leaf mapping, column extent and sorting descriptors" do
    leaves = [%{path: ["id"], physical_type: :int32}]
    meta = %{1 => 1, 2 => [0], 3 => ["id"], 4 => 0, 5 => 2, 6 => 20, 7 => 20, 9 => 4}
    column = %{2 => 0, 3 => meta, 4 => 25, 5 => 4}
    group = %{1 => [column], 2 => 20, 3 => 2, 4 => [%{1 => 0, 2 => false, 3 => false}]}
    assert {:ok, [%{valid: true}]} = ParquetRows.parse([group], leaves, 100)
    assert {:ok, [%{valid: false}]} = ParquetRows.parse([group], leaves, 20)

    assert {:ok, [%{schema_match: false, valid: false}]} =
             ParquetRows.parse([group], [%{path: ["x"], physical_type: :int32}], 100)

    assert {:error, :parquet_row_group_limit_or_invalid} =
             ParquetRows.parse(List.duplicate(group, 4097), leaves, 100)
  end
end
