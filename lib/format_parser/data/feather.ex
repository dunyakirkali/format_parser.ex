defmodule FormatParser.Data.Feather do
  @moduledoc "Bounded legacy Feather V1 CTable footer and column metadata. Feather V2 is Arrow IPC."
  alias FormatParser.Data
  alias FormatParser.Data.{ArrowBatch, FeatherArray, FlatBuffer}
  @max_metadata 8 * 1024 * 1024
  @max_columns 4096
  @units %{0 => :second, 1 => :millisecond, 2 => :microsecond, 3 => :nanosecond}

  @doc "Read Feather V1 metadata without inspecting array payloads or decoding values."
  @spec parse(binary()) :: Data.t()
  def parse(bytes) do
    base = %{
      file_size: byte_size(bytes),
      format_version: :v1,
      complete: false,
      data_payloads_read: false,
      records_extracted: false
    }

    result =
      case footer(bytes) do
        {:ok, offset, size, table} -> metadata(table, offset, size)
        {:error, issue} -> %{warnings: [issue]}
      end

    %Data{format: :feather, intrinsics: Map.merge(base, result)}
  end

  defp footer(bytes) when byte_size(bytes) >= 12 do
    finish = byte_size(bytes) - 8

    case binary_part(bytes, finish, 8) do
      <<size::little-32, "FEA1">> when size > @max_metadata ->
        {:error, :feather_metadata_limit}

      <<size::little-32, "FEA1">> when size > 0 and size <= finish - 4 ->
        offset = finish - size

        with {:ok, root} <- FlatBuffer.root(binary_part(bytes, offset, size)),
             do: {:ok, offset, size, root}

      <<_::32, "FEA1">> ->
        {:error, :feather_invalid_metadata_length}

      _ ->
        {:error, :feather_footer_magic_mismatch}
    end
  end

  defp footer(_), do: {:error, :feather_truncated_file}

  defp metadata(table, offset, size) do
    base = %{metadata_offset: offset, metadata_length: size}

    with {:ok, version} <- FlatBuffer.scalar(table, 3, :i32, 0),
         true <- version in 0..2 do
      Map.merge(base, table_fields(table, version, offset))
    else
      false -> Map.put(base, :warnings, [:feather_unsupported_internal_version])
      {:error, issue} -> Map.put(base, :warnings, [issue])
    end
  end

  defp table_fields(table, version, offset) do
    with {:ok, rows} when is_integer(rows) and rows >= 0 <- FlatBuffer.scalar(table, 1, :i64, 0),
         {:ok, description} <- FlatBuffer.string_length(table, 0),
         {:ok, user_metadata} <- FlatBuffer.string_length(table, 4),
         {:ok, vector} <- FlatBuffer.vector(table, 2, 4),
         true <- is_nil(vector) or vector.count <= @max_columns,
         {:ok, columns} <- ArrowBatch.collect(vector, &column(&1, &2, version, offset)) do
      fields = %{
        internal_version: version,
        row_count: rows,
        column_count: length(columns),
        description_bytes: description,
        description: description_text(table, description),
        user_metadata_bytes: user_metadata,
        columns: columns
      }

      warnings = warnings(fields, offset)

      Map.merge(fields, %{
        complete: warnings == [],
        warnings: warnings,
        statistics: stats(columns)
      })
    else
      false -> %{internal_version: version, warnings: [:feather_column_limit]}
      {:error, issue} -> %{internal_version: version, warnings: [issue]}
      _ -> %{internal_version: version, warnings: [:feather_invalid_row_count]}
    end
  end

  defp description_text(table, length) when is_integer(length) and length <= 4096 do
    case FlatBuffer.string(table, 0) do
      {:ok, text} -> text
      _ -> nil
    end
  end

  defp description_text(_, _), do: nil

  defp column(vector, index, version, offset) do
    with {:ok, table} <- FlatBuffer.element_table(vector, index),
         {:ok, name} when is_binary(name) and byte_size(name) <= 4096 <-
           FlatBuffer.string(table, 0),
         {:ok, array_table} when is_map(array_table) <- FlatBuffer.table(table, 1),
         {:ok, values} <- FeatherArray.parse(array_table, version, offset),
         {:ok, tag} <- FlatBuffer.scalar(table, 2, :u8, 0),
         {:ok, extra} <- FlatBuffer.table(table, 3),
         {:ok, logical} <- logical(tag, extra, values, version, offset),
         {:ok, user_metadata} <- FlatBuffer.string_length(table, 4) do
      {:ok,
       %{
         index: index,
         name: name,
         values: values,
         logical_type: logical,
         user_metadata_bytes: user_metadata
       }}
    else
      {:error, issue} -> {:error, issue}
      _ -> {:error, :feather_invalid_column}
    end
  end

  defp logical(0, nil, values, _, _),
    do: {:ok, %{type: values.physical_type, valid: values.layout_valid}}

  defp logical(1, table, values, version, offset) when is_map(table) do
    with {:ok, levels_table} when is_map(levels_table) <- FlatBuffer.table(table, 0),
         {:ok, levels} <- FeatherArray.parse(levels_table, version, offset),
         {:ok, ordered} <- FlatBuffer.scalar(table, 1, :bool, false) do
      index_valid =
        values.physical_type in [:int8, :int16, :int32, :int64, :uint8, :uint16, :uint32, :uint64]

      {:ok,
       %{
         type: :category,
         index_type: values.physical_type,
         ordered: ordered,
         level_count: levels.length,
         levels: levels,
         valid: index_valid and values.layout_valid == true and levels.layout_valid == true
       }}
    else
      {:error, issue} -> {:error, issue}
      _ -> {:error, :feather_invalid_category}
    end
  end

  defp logical(2, table, values, _, _) when is_map(table) do
    with {:ok, unit} <- FlatBuffer.scalar(table, 0, :i8, 0),
         {:ok, timezone} <- FlatBuffer.string(table, 1) do
      valid =
        values.physical_type == :int64 and Map.has_key?(@units, unit) and
          (is_nil(timezone) or byte_size(timezone) <= 4096)

      {:ok,
       %{type: :timestamp, unit: unit(unit), timezone: if(valid, do: timezone), valid: valid}}
    end
  end

  defp logical(3, table, values, _, _) when is_map(table),
    do: {:ok, %{type: :date32, valid: values.physical_type == :int32}}

  defp logical(4, table, values, _, _) when is_map(table) do
    with {:ok, unit} <- FlatBuffer.scalar(table, 0, :i8, 0) do
      {:ok,
       %{
         type: :time,
         unit: unit(unit),
         valid:
           (values.physical_type == :int32 and unit in [0, 1]) or
             (values.physical_type == :int64 and unit in [2, 3])
       }}
    end
  end

  defp logical(tag, _, _, _, _) when tag > 4, do: {:ok, %{type: {:unknown, tag}, valid: nil}}
  defp logical(_, _, _, _, _), do: {:error, :feather_invalid_logical_type_union}
  defp unit(value), do: Map.get(@units, value, {:unknown, value})

  defp arrays(columns),
    do:
      Enum.flat_map(columns, fn column ->
        [column.values] ++
          if(is_map(column.logical_type[:levels]), do: [column.logical_type.levels], else: [])
      end)

  defp warnings(fields, offset) do
    columns = fields.columns
    arrays = arrays(columns)

    []
    |> note(fields.internal_version == 2 and rem(offset, 8) != 0, :feather_unaligned_metadata)
    |> note(
      Enum.any?(columns, &(&1.values.length != fields.row_count)),
      :feather_row_count_mismatch
    )
    |> note(
      Enum.any?(columns, &(&1.logical_type.valid != true)),
      :feather_invalid_or_unsupported_logical_type
    )
    |> note(not disjoint?(arrays), :feather_overlapping_arrays)
    |> Kernel.++(arrays |> Enum.map(& &1.warning) |> Enum.reject(&is_nil/1))
    |> Enum.uniq()
  end

  defp disjoint?(arrays),
    do:
      arrays
      |> Enum.reject(&(&1.total_bytes == 0))
      |> Enum.sort_by(& &1.offset)
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.all?(fn [a, b] -> a.end_offset <= b.offset end)

  defp note(warnings, true, issue), do: [issue | warnings]
  defp note(warnings, _, _), do: warnings

  defp stats(columns) do
    arrays = arrays(columns)

    %{
      column_count: length(columns),
      logical_types: Enum.frequencies_by(columns, & &1.logical_type.type),
      null_count: Enum.sum(Enum.map(columns, & &1.values.null_count)),
      array_count: length(arrays),
      category_column_count: Enum.count(columns, &(&1.logical_type.type == :category)),
      total_array_bytes: Enum.sum(Enum.map(arrays, & &1.total_bytes))
    }
  end
end
