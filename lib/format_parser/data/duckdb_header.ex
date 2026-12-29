defmodule FormatParser.Data.DuckDBHeader do
  @moduledoc """
  Bounded DuckDB storage headers for versions 64–68, based on the tagged
  v1.1.0, v1.4.3 and v1.5.0 single-file block managers. Only plaintext,
  checksum-valid checkpoint headers with plausible geometry are selected.
  A corrupt alternate is reported, not used as a catalog pointer.
  """

  import Bitwise

  @header_size 4096
  @block_start 3 * @header_size
  @invalid_pointer 0xFFFFFFFFFFFFFFFF
  @block_id_mask 0x00FFFFFFFFFFFFFF
  @mask64 0xFFFFFFFFFFFFFFFF
  @allocation_sizes [16_384, 32_768, 65_536, 131_072, 262_144]

  @doc "Read the main header and select a valid checkpoint, without decrypting or accessing files."
  @spec parse(binary()) :: {:ok, map()} | {:error, atom()}
  def parse(<<stored::little-64, "DUCK", version::little-64, _::binary>> = file) do
    if byte_size(file) >= @header_size do
      payload = binary_part(file, 8, @header_size - 8)

      if checksum(payload) == stored do
        read_headers(file, main_header(payload, version))
      else
        {:error, :duckdb_main_checksum}
      end
    else
      {:error, :duckdb_main_truncated}
    end
  end

  def parse(_), do: {:error, :duckdb_signature}

  @doc "DuckDB's 64-bit checksum over complete, eight-byte-aligned storage payloads."
  @spec checksum(binary()) :: non_neg_integer()
  def checksum(bytes) when rem(byte_size(bytes), 8) == 0, do: checksum_words(bytes, 5381)

  defp checksum_words(<<>>, acc), do: acc

  defp checksum_words(<<word::little-64, rest::binary>>, acc),
    do: checksum_words(rest, bxor(acc, band(word * 0xBF58476D1CE4E5B9, @mask64)))

  defp main_header(
         <<"DUCK", _::little-64, f1::little-64, f2::little-64, f3::little-64, f4::little-64,
           library::binary-size(32), source::binary-size(32), _::binary>>,
         version
       ) do
    supported = version in 64..68
    encrypted = if supported, do: band(f1, 1) != 0, else: nil

    %{
      storage_version: version,
      supported_storage_version: supported,
      library_version: fixed_text(library),
      source_id: fixed_text(source),
      flags: [f1, f2, f3, f4],
      encrypted: encrypted,
      main_checksum_valid: true,
      header_size: @header_size,
      block_start: @block_start,
      database_headers: [],
      selected_header: nil,
      block_allocation_size: nil,
      block_header_size: nil,
      physical_block_count: nil,
      absent_declared_blocks: nil,
      trailing_bytes: nil,
      metadata_block: nil,
      free_list: nil,
      block_count: nil,
      serialization_compatibility: nil,
      warnings: []
    }
  end

  defp fixed_text(bytes) do
    value = hd(:binary.split(bytes, <<0>>))
    if String.valid?(value) and String.printable?(value) and value != "", do: value
  end

  defp read_headers(_file, %{supported_storage_version: false} = main),
    do: {:ok, %{main | warnings: [:duckdb_unsupported_storage_version]}}

  defp read_headers(file, %{encrypted: true} = main) do
    # The plaintext main header stores only descriptive cipher/version IDs here.
    # Canary, identifier, IV/tag and encrypted checkpoint bytes are not retained.
    <<_::binary-size(116), kdf, aad, cipher, encryption_version, key_length::little-32,
      _::binary>> = file

    metadata = %{
      cipher_id: cipher,
      cipher: Map.get(%{1 => :aes_gcm, 2 => :aes_ctr, 3 => :aes_cbc}, cipher, :unknown),
      kdf_id: kdf,
      kdf: Map.get(%{0 => :default, 1 => :sha256, 2 => :pbkdf2}, kdf, :unknown),
      additional_authenticated_data: aad,
      encryption_version: encryption_version,
      key_length_bytes: key_length
    }

    {:ok,
     main
     |> Map.put(:encryption, metadata)
     |> Map.put(:warnings, [:duckdb_encrypted_headers])}
  end

  defp read_headers(_file, %{flags: flags} = main) when flags != [0, 0, 0, 0],
    do: {:ok, %{main | warnings: [:duckdb_unknown_header_flags]}}

  defp read_headers(file, main) do
    headers = for index <- 1..2, do: checkpoint(file, index, main.storage_version)

    # Upstream chooses header 2 when iteration numbers tie. A damaged alternate
    # is not trusted here, even though DuckDB itself may decline to open the file.
    selected =
      headers
      |> Enum.filter(& &1.valid)
      |> Enum.max_by(&{&1.iteration, &1.index}, fn -> nil end)

    {:ok, apply_checkpoint(main, headers, selected)}
  end

  defp checkpoint(file, index, _version) when byte_size(file) < (index + 1) * @header_size,
    do: %{index: index, checksum_valid: nil, valid: false, warnings: [:duckdb_header_truncated]}

  defp checkpoint(file, index, version) do
    <<stored::little-64, payload::binary>> = binary_part(file, index * @header_size, @header_size)

    if checksum(payload) == stored do
      checkpoint_fields(payload, file, index, version)
    else
      %{index: index, checksum_valid: false, valid: false, warnings: [:duckdb_header_checksum]}
    end
  end

  defp checkpoint_fields(
         <<iteration::little-64, meta::little-64, free::little-64, count::little-64,
           allocation::little-64, vector::little-64, compatibility::little-64, _::binary>>,
         file,
         index,
         version
       ) do
    allocation_size = if allocation == 0, do: 262_144, else: allocation
    vector_size = if vector == 0, do: 2048, else: vector
    compatibility = if version == 64, do: 1, else: compatibility
    available = max(byte_size(file) - @block_start, 0)

    geometry = %{
      index: index,
      checksum_valid: true,
      iteration: iteration,
      metadata_block: meta,
      free_list: free,
      block_count: count,
      block_allocation_size: allocation_size,
      block_header_size: 8,
      vector_size: vector_size,
      serialization_compatibility: compatibility
    }

    validate_checkpoint(geometry, available)
  end

  defp validate_checkpoint(%{block_allocation_size: size} = geometry, available)
       when size in @allocation_sizes do
    physical = div(available, size)
    trailing = rem(available, size)

    # DuckDB writes the checkpoint then truncates contiguous trailing free blocks.
    # The declared count can exceed the physical extent; every chased pointer
    # must still be below BOTH limits. The free list can explain absent blocks.
    pointer_limit = min(geometry.block_count, physical)
    absent = max(geometry.block_count - physical, 0)

    errors =
      []
      |> warn(geometry.vector_size != 2048, :duckdb_unsupported_vector_size)
      |> warn(geometry.serialization_compatibility not in 1..7, :duckdb_unsupported_serialization)
      |> warn(
        not valid_pointer?(geometry.metadata_block, pointer_limit),
        :duckdb_metadata_pointer
      )
      |> warn(
        not valid_pointer?(geometry.free_list, pointer_limit),
        :duckdb_free_list_pointer
      )

    Map.merge(geometry, %{
      physical_block_count: physical,
      absent_declared_blocks: absent,
      trailing_bytes: trailing,
      valid: errors == [],
      warnings: warn(errors, absent > 0, :duckdb_declared_blocks_absent)
    })
  end

  defp validate_checkpoint(geometry, _available),
    do: Map.merge(geometry, %{valid: false, warnings: [:duckdb_invalid_block_size]})

  defp valid_pointer?(@invalid_pointer, _), do: true

  defp valid_pointer?(pointer, count),
    do: band(pointer, @block_id_mask) < count and pointer >>> 56 < 64

  defp warn(warnings, true, warning), do: [warning | warnings]
  defp warn(warnings, false, _warning), do: warnings

  defp apply_checkpoint(main, headers, nil),
    do: %{main | database_headers: headers, warnings: [:duckdb_no_valid_checkpoint]}

  defp apply_checkpoint(main, headers, selected) do
    warnings =
      []
      |> warn(Enum.any?(headers, &(not &1.valid)), :duckdb_invalid_alternate_header)
      |> warn(selected.trailing_bytes > 0, :duckdb_partial_trailing_block)
      |> warn(selected.absent_declared_blocks > 0, :duckdb_declared_blocks_absent)

    main
    |> Map.merge(
      Map.take(selected, [
        :metadata_block,
        :free_list,
        :block_count,
        :block_allocation_size,
        :block_header_size,
        :physical_block_count,
        :absent_declared_blocks,
        :trailing_bytes,
        :serialization_compatibility,
        :vector_size,
        :iteration
      ])
    )
    |> Map.merge(%{database_headers: headers, selected_header: selected, warnings: warnings})
  end
end
