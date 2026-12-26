defmodule FormatParser.Image.EXRChunks do
  @moduledoc false
  @max_offsets 100_000
  @lines %{
    none: 1,
    rle: 1,
    zips: 1,
    zip: 16,
    piz: 32,
    pxr24: 16,
    b44: 32,
    b44a: 32,
    dwaa: 32,
    dwab: 256,
    htj2k256: 256,
    htj2k32: 32,
    lj2k: 256,
    zstd: 1
  }

  @doc "Summarizes chunk-offset tables without following offsets into pixel data."
  @spec tables(binary(), list(map()), non_neg_integer(), boolean(), map()) ::
          {list(map()), list(atom())}
  def tables(_file, parts, _offset, false, _flags), do: {parts, []}

  def tables(file, parts, offset, true, flags) do
    counts = Enum.map(parts, &chunk_count(&1, flags))

    if Enum.all?(counts, &is_integer/1) do
      table_end = offset + Enum.sum(counts) * 8
      read_tables(file, Enum.zip(parts, counts), {offset, table_end, @max_offsets}, [])
    else
      {parts, [:unknown_chunk_table_size]}
    end
  end

  defp read_tables(_, [], _, acc), do: {Enum.reverse(acc), []}

  defp read_tables(file, [{part, count} | rest], {offset, table_end, left}, acc)
       when count <= left and table_end <= byte_size(file) do
    bytes = binary_part(file, offset, count * 8)
    offsets = for <<n::little-64 <- bytes>>, do: n
    invalid = Enum.count(offsets, &(&1 < table_end or &1 >= byte_size(file)))
    table = %{offset: offset, count: count, offsets: offsets, invalid_offset_count: invalid}

    read_tables(file, rest, {offset + count * 8, table_end, left - count}, [
      Map.put(part, :chunk_table, table) | acc
    ])
  end

  defp read_tables(file, entries, {_offset, table_end, _left}, acc) do
    warning = if table_end > byte_size(file), do: :truncated_chunk_table, else: :chunk_table_limit
    {Enum.reverse(acc) ++ Enum.map(entries, &elem(&1, 0)), [warning]}
  end

  defp chunk_count(%{declared_chunk_count: n}, _) when is_integer(n) and n >= 0, do: n
  defp chunk_count(_, %{multipart: true}), do: nil
  defp chunk_count(_, %{deep: true}), do: nil
  defp chunk_count(part, %{tiled: true}), do: tiled_count(part.data_window, part.tiles)

  defp chunk_count(%{data_window: %{height: height}, compression: compression}, _) do
    case Map.get(@lines, compression) do
      nil -> nil
      lines -> ceil_div(height, lines)
    end
  end

  defp chunk_count(_, _), do: nil

  defp tiled_count(%{width: w, height: h}, %{
         width: tw,
         height: th,
         level_mode: mode,
         rounding_mode: rounding
       })
       when tw > 0 and th > 0 and rounding in [:down, :up] do
    xs = levels(w, rounding)
    ys = levels(h, rounding)

    case mode do
      :one_level ->
        ceil_div(w, tw) * ceil_div(h, th)

      :mipmap ->
        last = max(length(xs), length(ys)) - 1

        Enum.sum(
          for i <- 0..last, do: ceil_div(Enum.at(xs, i, 1), tw) * ceil_div(Enum.at(ys, i, 1), th)
        )

      :ripmap ->
        Enum.sum(Enum.map(xs, &ceil_div(&1, tw))) * Enum.sum(Enum.map(ys, &ceil_div(&1, th)))

      _ ->
        nil
    end
  end

  defp tiled_count(_, _), do: nil

  defp levels(1, _), do: [1]
  defp levels(n, :down), do: [n | levels(div(n, 2), :down)]
  defp levels(n, :up), do: [n | levels(ceil_div(n, 2), :up)]
  defp ceil_div(n, d), do: div(n + d - 1, d)
end
