defmodule FormatParser.Data.DuckDBHeaderTest do
  use ExUnit.Case, async: true

  alias FormatParser.Data.DuckDBHeader

  @invalid 0xFFFFFFFFFFFFFFFF

  test "real v1.1 fixture checksums and alternating checkpoints" do
    file = File.read!("priv/test.duckdb")
    assert {:ok, metadata} = DuckDBHeader.parse(file)
    assert metadata.storage_version == 64
    assert metadata.library_version == "v1.1.0"
    assert metadata.source_id == "fa5c2fe15f"

    assert [%{valid: true, iteration: 1}, %{valid: true, iteration: 0}] =
             metadata.database_headers

    assert metadata.selected_header.index == 1
    assert metadata.block_count == 19
    assert metadata.physical_block_count == 19
    assert metadata.block_allocation_size == 262_144
    assert metadata.metadata_block == 0
    assert metadata.free_list == 0x200000000000000F

    <<checksum::little-64, block::binary-size(262_136)>> = binary_part(file, 12_288, 262_144)
    assert DuckDBHeader.checksum(block) == checksum
  end

  test "empty checkpoint tie chooses the second header and resolves legacy defaults" do
    file =
      main(64) <>
        checkpoint(0, @invalid, @invalid, 0, 0, 0, 7) <>
        checkpoint(0, @invalid, @invalid, 0, 0, 0, 6)

    assert {:ok, metadata} = DuckDBHeader.parse(file)
    assert metadata.selected_header.index == 2
    assert metadata.block_allocation_size == 262_144
    assert metadata.vector_size == 2048
    assert metadata.serialization_compatibility == 1
    assert metadata.metadata_block == @invalid
  end

  test "latest supported geometry and serialization compatibility are retained" do
    file =
      main(68) <>
        checkpoint(3, 0, @invalid, 1, 16_384, 2048, 7) <>
        checkpoint(2, 0, @invalid, 1, 16_384, 2048, 7) <> :binary.copy(<<0>>, 32_768) <> <<1>>

    assert {:ok, metadata} = DuckDBHeader.parse(file)
    assert metadata.selected_header.index == 1
    assert metadata.block_allocation_size == 16_384
    assert metadata.physical_block_count == 2
    assert metadata.block_count == 1
    assert metadata.trailing_bytes == 1
    assert metadata.serialization_compatibility == 7
    assert :duckdb_partial_trailing_block in metadata.warnings
  end

  test "checksum damage is never used as a checkpoint" do
    good = checkpoint(5, @invalid, @invalid, 0, 16_384, 2048, 6)
    <<_, tail::binary>> = checkpoint(7, @invalid, @invalid, 0, 16_384, 2048, 6)
    bad = <<0, tail::binary>>
    assert {:ok, metadata} = DuckDBHeader.parse(main(67) <> good <> bad)
    assert metadata.selected_header.index == 1
    assert %{checksum_valid: false, valid: false} = Enum.at(metadata.database_headers, 1)
    assert :duckdb_invalid_alternate_header in metadata.warnings

    <<_, tail::binary>> = main(67)

    assert DuckDBHeader.parse(<<0, tail::binary>> <> good <> good) ==
             {:error, :duckdb_main_checksum}
  end

  test "invalid geometry and packed pointer bounds cannot select malicious offsets" do
    good = checkpoint(0, @invalid, @invalid, 0, 16_384, 2048, 6)
    physical = :binary.copy(<<0>>, 16_384)

    for {bad, warning} <- [
          {checkpoint(8, 1, @invalid, 2, 16_384, 2048, 6), :duckdb_metadata_pointer},
          {checkpoint(8, 0, @invalid, 1, 1, 2048, 6), :duckdb_invalid_block_size},
          {checkpoint(8, 1, @invalid, 1, 16_384, 2048, 6), :duckdb_metadata_pointer},
          {checkpoint(8, 0, 0x4000000000000000, 1, 16_384, 2048, 6), :duckdb_free_list_pointer},
          {checkpoint(8, 0, @invalid, 1, 16_384, 1024, 6), :duckdb_unsupported_vector_size},
          {checkpoint(8, 0, @invalid, 1, 16_384, 2048, 999), :duckdb_unsupported_serialization}
        ] do
      assert {:ok, metadata} = DuckDBHeader.parse(main(67) <> bad <> good <> physical)
      assert metadata.selected_header.index == 2
      assert warning in hd(metadata.database_headers).warnings
    end
  end

  test "real compacted database retains declared trailing free blocks without invalidating the latest checkpoint" do
    assert {:ok, metadata} = DuckDBHeader.parse(File.read!("priv/test-duckdb-new.duckdb"))
    assert metadata.selected_header.iteration == 3
    assert metadata.block_count == 18
    assert metadata.physical_block_count == 2
    assert metadata.absent_declared_blocks == 16
    assert :duckdb_declared_blocks_absent in metadata.warnings
  end

  test "real encrypted v1.4.3 main header exposes only descriptive encryption metadata" do
    assert {:ok, metadata} = DuckDBHeader.parse(File.read!("priv/test-duckdb-encrypted.duckdb"))
    assert metadata.encrypted
    assert metadata.storage_version == 67

    assert metadata.encryption == %{
             cipher_id: 1,
             cipher: :aes_gcm,
             kdf_id: 1,
             kdf: :sha256,
             additional_authenticated_data: 0,
             encryption_version: 0,
             key_length_bytes: 32
           }

    assert metadata.selected_header == nil
  end

  test "unknown and encrypted header bodies remain opaque" do
    assert {:ok, unknown} = DuckDBHeader.parse(main(999) <> :binary.copy(<<255>>, 8192))
    assert unknown.selected_header == nil
    assert unknown.encrypted == nil
    assert unknown.warnings == [:duckdb_unsupported_storage_version]

    encrypted = main(68, 1, <<0, 0, 2, 1, 0, 0, 0, 0>>) <> :binary.copy(<<255>>, 8192)
    assert {:ok, metadata} = DuckDBHeader.parse(encrypted)
    assert metadata.encrypted
    assert %{cipher_id: 2, cipher: :aes_ctr, encryption_version: 1} = metadata.encryption
    assert metadata.selected_header == nil
    assert metadata.database_headers == []
    refute Map.has_key?(metadata.encryption, :canary)

    assert {:ok, unknown_flags} = DuckDBHeader.parse(main(68, 2))
    assert unknown_flags.warnings == [:duckdb_unknown_header_flags]
  end

  test "truncated and unsigned headers fail without reading beyond file" do
    assert DuckDBHeader.parse(<<0::64, "DUCK", 64::little-64>>) ==
             {:error, :duckdb_main_truncated}

    assert DuckDBHeader.parse("not a database") == {:error, :duckdb_signature}
    assert {:ok, metadata} = DuckDBHeader.parse(main(64))
    assert metadata.selected_header == nil
    assert metadata.warnings == [:duckdb_no_valid_checkpoint]
    assert Enum.all?(metadata.database_headers, &(not &1.valid))
  end

  defp main(version, flags \\ 0, encryption \\ <<0::64>>) do
    page(
      <<"DUCK", version::little-64, flags::little-64, 0::192, "v1.5.0", 0::208, "test-source",
        0::168, encryption::binary>>
    )
  end

  defp checkpoint(iteration, meta, free, count, allocation, vector, compatibility) do
    page(
      <<iteration::little-64, meta::little-64, free::little-64, count::little-64,
        allocation::little-64, vector::little-64, compatibility::little-64>>
    )
  end

  defp page(prefix) do
    payload = prefix <> :binary.copy(<<0>>, 4088 - byte_size(prefix))
    <<DuckDBHeader.checksum(payload)::little-64, payload::binary>>
  end
end
