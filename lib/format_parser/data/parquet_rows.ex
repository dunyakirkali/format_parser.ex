defmodule FormatParser.Data.ParquetRows do
  @moduledoc "Bounded Parquet row-group and column-chunk inventory with schema associations."
  alias FormatParser.Data.{ParquetColumn, ParquetFields}
  alias ParquetFields, as: F
  @max_groups 4096
  @max_chunks 16_384

  @doc "Builds row groups and validates local extents and leaf column order."
  @spec parse(term(), list(), non_neg_integer()) :: {:ok, list()} | {:error, atom()}
  def parse(groups, leaves, footer) when is_list(groups) and length(groups) <= @max_groups do
    parse_groups(groups, leaves, footer, @max_chunks, 0, [])
  end

  def parse(_, _, _), do: {:error, :parquet_row_group_limit_or_invalid}

  defp parse_groups([], _, _, _, _, acc), do: {:ok, Enum.reverse(acc)}

  defp parse_groups([raw | rest], leaves, footer, budget, index, acc) when is_map(raw) do
    parse_group(raw, rest, leaves, footer, budget, index, acc)
  end

  defp parse_groups(_, _, _, _, _, _), do: {:error, :invalid_parquet_row_group}

  defp parse_group(%{1 => columns} = raw, rest, leaves, footer, budget, index, acc)
       when is_list(columns) and length(columns) <= budget do
    parsed = Enum.map(columns, &ParquetColumn.parse(&1, footer))
    rows = F.count(raw[3])
    total = F.count(raw[2])
    sorting = F.list(raw[4], &sorting_column(&1, length(leaves)))

    group = %{
      index: index,
      ordinal: F.count(raw[7]),
      num_rows: rows,
      total_byte_size: total,
      total_compressed_size: F.count(raw[6]),
      file_offset: F.count(raw[5]),
      columns: parsed,
      column_count: length(parsed),
      sorting_columns: sorting,
      schema_match: schema_match?(parsed, leaves),
      valid: group_valid?(parsed, leaves, rows, total, sorting)
    }

    parse_groups(rest, leaves, footer, budget - length(columns), index + 1, [group | acc])
  end

  defp parse_group(_, _, _, _, _, _, _), do: {:error, :parquet_column_chunk_limit_or_invalid}

  defp sorting_column(raw, count) when is_map(raw) do
    index = F.count(raw[1])
    desc = F.bool(raw[2])
    nulls = F.bool(raw[3])

    %{
      column_index: index,
      descending: desc,
      nulls_first: nulls,
      valid: is_integer(index) and index < count and is_boolean(desc) and is_boolean(nulls)
    }
  end

  defp sorting_column(_, _), do: %{valid: false}

  defp group_valid?(columns, leaves, rows, total, sorting) do
    is_integer(rows) and is_integer(total) and length(columns) == length(leaves) and
      Enum.all?(columns, & &1.valid) and schema_match?(columns, leaves) != false and
      (is_nil(sorting) or Enum.all?(sorting, & &1.valid))
  end

  defp schema_match?(columns, leaves) do
    if length(columns) == length(leaves) do
      matches = Enum.zip_with(columns, leaves, &matches_leaf?/2)

      cond do
        false in matches -> false
        nil in matches -> nil
        true -> true
      end
    else
      false
    end
  end

  defp matches_leaf?(%{metadata: %{path: path, physical_type: kind}}, leaf),
    do: path == leaf.path and kind == leaf.physical_type

  defp matches_leaf?(%{encrypted: true}, _), do: nil
  defp matches_leaf?(_, _), do: false
end
