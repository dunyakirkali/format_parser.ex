defmodule FormatParser.Data.Parquet do
  @moduledoc "Bounded Parquet footer metadata; never reads table records or data/index pages."
  alias FormatParser.Data
  alias FormatParser.Data.{ParquetFields, ParquetRows, ParquetSchema, ThriftCompact}
  alias ParquetFields, as: F
  @max_footer 8 * 1024 * 1024

  @doc "Parses the footer of a PAR1 or PARE image, preserving signature-only detection."
  @spec parse(binary()) :: Data.t()
  def parse(bytes) do
    base = %{
      file_size: byte_size(bytes),
      complete: false,
      data_pages_read: false,
      records_extracted: false,
      warnings: []
    }

    metadata =
      case footer(bytes) do
        {:ok, frame, footer_bytes} -> decode(frame, footer_bytes)
        {:error, reason} -> %{warnings: [reason]}
      end

    %Data{format: :pqt, intrinsics: Map.merge(base, metadata)}
  end

  defp footer(bytes) when byte_size(bytes) >= 12 do
    <<magic::binary-size(4), _::binary>> = bytes
    finish = byte_size(bytes) - 8
    <<size::little-32, end_magic::binary-size(4)>> = binary_part(bytes, finish, 8)

    cond do
      magic != end_magic or magic not in ["PAR1", "PARE"] ->
        {:error, :parquet_magic_mismatch}

      size > @max_footer ->
        {:error, :parquet_footer_limit}

      size == 0 or size > finish - 4 ->
        {:error, :invalid_parquet_footer_size}

      true ->
        offset = finish - size

        {:ok,
         %{
           magic: magic,
           footer_offset: offset,
           footer_size: size,
           encrypted_footer: magic == "PARE"
         }, binary_part(bytes, offset, size)}
    end
  end

  defp footer(_), do: {:error, :truncated_parquet_footer}

  defp decode(%{encrypted_footer: true} = frame, bytes) do
    with {:ok, fields, consumed} <- ThriftCompact.read(bytes),
         encryption when is_map(encryption) <- F.encryption(fields[1]),
         {:ok, encrypted_size} <- encrypted_length(bytes, consumed) do
      Map.merge(frame, %{
        encryption: encryption,
        footer_key_metadata: F.bytes(fields[2]),
        crypto_metadata_bytes: consumed,
        encrypted_metadata_bytes: encrypted_size + 4,
        encrypted_ciphertext_bytes: encrypted_size - 28,
        warnings: [:encrypted_parquet_footer]
      })
    else
      _ -> Map.put(frame, :warnings, [:invalid_encrypted_parquet_footer])
    end
  end

  defp encrypted_length(bytes, consumed) when consumed + 4 <= byte_size(bytes) do
    <<size::little-32>> = binary_part(bytes, consumed, 4)
    if size >= 28 and consumed + 4 + size == byte_size(bytes), do: {:ok, size}, else: :error
  end

  defp encrypted_length(_, _), do: :error

  defp decode(frame, bytes) do
    case ThriftCompact.read(bytes) do
      {:ok, fields, consumed} -> plaintext(frame, fields, byte_size(bytes) - consumed)
      {:error, issue} -> Map.put(frame, :warnings, [issue])
    end
  end

  defp plaintext(frame, fields, trailing) do
    encryption = F.encryption(fields[8])

    base =
      Map.merge(frame, %{
        version: F.count(fields[1]),
        num_rows: F.count(fields[3]),
        created_by: F.text(fields[6]),
        key_value_metadata: F.key_values(fields[5]),
        column_orders: F.list(fields[7], &F.union(&1, :column_order)),
        encryption: encryption,
        footer_signing_key_metadata: F.bytes(fields[9]),
        footer_signature_bytes: trailing,
        footer_signature_verified: nil,
        unknown_field_ids: Enum.reject(Map.keys(fields), &(&1 in 1..9)) |> Enum.sort()
      })

    with {:ok, schema} <- ParquetSchema.parse(fields[2]),
         {:ok, groups} <- ParquetRows.parse(fields[4], schema.leaf_columns, frame.footer_offset) do
      finish(base, schema, groups)
    else
      {:error, issue} -> Map.put(base, :warnings, [issue])
    end
  end

  defp finish(base, schema, groups) do
    stats = Map.put(statistics(groups), :leaf_column_count, length(schema.leaf_columns))
    warnings = warnings(base, schema, groups, stats)

    Map.merge(base, %{
      schema: schema,
      row_groups: groups,
      statistics: stats,
      complete: warnings == [],
      warnings: warnings
    })
  end

  defp warnings(base, schema, groups, stats) do
    []
    |> note(is_nil(base.version) or is_nil(base.num_rows), :invalid_parquet_required_metadata)
    |> note(base.num_rows != stats.row_group_rows, :parquet_row_count_mismatch)
    |> note(Enum.any?(groups, &(not &1.valid)), :invalid_parquet_row_group_or_column)
    |> note(
      is_list(base.column_orders) and length(base.column_orders) != length(schema.leaf_columns),
      :parquet_column_order_mismatch
    )
    |> note(not valid_trailer?(base), :invalid_parquet_footer_trailing_bytes)
  end

  defp valid_trailer?(%{encryption: nil, footer_signature_bytes: 0}), do: true

  defp valid_trailer?(%{encryption: encryption, footer_signature_bytes: 28})
       when is_map(encryption), do: true

  defp valid_trailer?(_), do: false
  defp note(warnings, true, issue), do: [issue | warnings]
  defp note(warnings, _, _), do: warnings

  defp statistics(groups) do
    columns = Enum.flat_map(groups, & &1.columns)
    metadata = Enum.map(columns, & &1.metadata) |> Enum.filter(&is_map/1)

    %{
      row_group_count: length(groups),
      row_group_rows: sum(groups, :num_rows),
      column_chunk_count: length(columns),
      encrypted_column_chunk_count: Enum.count(columns, & &1.encrypted),
      external_column_chunk_count: Enum.count(columns, &(&1.location == :external)),
      metadata_column_count: length(metadata),
      declared_uncompressed_bytes:
        if(length(metadata) == length(columns), do: sum(metadata, :total_uncompressed_size)),
      declared_compressed_bytes:
        if(length(metadata) == length(columns), do: sum(metadata, :total_compressed_size)),
      known_column_uncompressed_bytes: sum(metadata, :total_uncompressed_size),
      known_column_compressed_bytes: sum(metadata, :total_compressed_size),
      codecs: Enum.frequencies_by(metadata, & &1.codec),
      encodings: metadata |> Enum.flat_map(&(&1.encodings || [])) |> Enum.frequencies()
    }
  end

  defp sum(values, key) do
    sizes = Enum.map(values, &Map.get(&1, key))
    if Enum.all?(sizes, &is_integer/1), do: Enum.sum(sizes), else: nil
  end
end
