defmodule FormatParser.Archive.DeflateScan do
  @moduledoc """
  Bounded RFC 1951 raw Deflate structural scanner for member metadata.

  Walks stored, fixed and dynamic blocks, validates Huffman code lengths and
  backward references, and counts output bytes without materializing any
  decompressed payload. The stream boundary includes the final partial byte
  but excludes trailing bytes.
  """

  import Bitwise

  @symbol_limit 2_000_000
  @block_limit 8192
  @code_order [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
  @lengths {3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99,
            115, 131, 163, 195, 227, 258}

  @doc "Scan one raw Deflate stream under a bounded block and symbol budget."
  @spec scan(binary(), non_neg_integer()) :: {:ok, map()} | {:error, atom()}
  def scan(bytes, max_symbols \\ @symbol_limit)

  def scan(bytes, max_symbols)
      when is_binary(bytes) and is_integer(max_symbols) and max_symbols > 0 do
    budget = min(max_symbols, @symbol_limit)

    state = %{
      bytes: bytes,
      pos: 0,
      output: 0,
      remaining: budget,
      blocks: %{stored: 0, fixed: 0, dynamic: 0},
      block_count: 0,
      fixed_trees: nil,
      literal_count: 0,
      match_count: 0,
      stored_bytes: 0
    }

    state = blocks(state)

    {:ok,
     %{
       compressed_size: div(state.pos + 7, 8),
       uncompressed_size: state.output,
       blocks: state.blocks,
       symbols: budget - state.remaining,
       padding_bits: rem(8 - rem(state.pos, 8), 8),
       literal_count: state.literal_count,
       match_count: state.match_count,
       stored_bytes: state.stored_bytes
     }}
  catch
    {:deflate_error, reason} -> {:error, reason}
  end

  def scan(_, _), do: {:error, :deflate_symbol_limit}

  defp blocks(%{block_count: count}) when count >= @block_limit,
    do: fail(:deflate_block_limit)

  defp blocks(state) do
    {flags, state} = read(charge(state), 3)
    final = band(flags, 1) == 1
    state = %{state | block_count: state.block_count + 1}
    state = block(state, flags >>> 1)
    if final, do: state, else: blocks(state)
  end

  defp block(state, 0), do: stored_block(count_block(state, :stored))

  defp block(state, 1) do
    {trees, state} = fixed_trees(count_block(state, :fixed))
    compressed_block(state, trees)
  end

  defp block(state, 2) do
    {trees, state} = dynamic_trees(count_block(state, :dynamic))
    compressed_block(state, trees)
  end

  defp block(_, 3), do: fail(:deflate_reserved_block)

  defp count_block(state, type),
    do: %{state | blocks: Map.update!(state.blocks, type, &(&1 + 1))}

  defp stored_block(state) do
    state = %{state | pos: div(state.pos + 7, 8) * 8}
    {length, state} = read(state, 16)
    {complement, state} = read(state, 16)

    if bxor(length, complement) != 0xFFFF, do: fail(:deflate_stored_length)

    finish = state.pos + length * 8

    if finish > bit_size(state.bytes), do: fail(:deflate_truncated)

    %{
      state
      | pos: finish,
        output: state.output + length,
        stored_bytes: state.stored_bytes + length
    }
  end

  defp fixed_trees(%{fixed_trees: nil} = state) do
    literal_lengths =
      List.duplicate(8, 144) ++
        List.duplicate(9, 112) ++
        List.duplicate(7, 24) ++
        List.duplicate(8, 8)

    trees = {tree(literal_lengths, :literal), tree(List.duplicate(5, 32), :distance)}
    {trees, %{state | fixed_trees: trees}}
  end

  defp fixed_trees(state), do: {state.fixed_trees, state}

  defp dynamic_trees(state) do
    {hlit, state} = read(state, 5)
    {hdist, state} = read(state, 5)
    {hclen, state} = read(state, 4)
    if hlit > 29, do: fail(:deflate_invalid_tree)

    {code_lengths, state} = code_lengths(state, hclen + 4)
    code_tree = tree(code_lengths, :code)
    {lengths, state} = expand_lengths(state, code_tree, hlit + hdist + 258, [])
    {literal, distance} = Enum.split(lengths, hlit + 257)

    if Enum.at(literal, 256) == 0, do: fail(:deflate_invalid_tree)

    {{tree(literal, :literal), tree(distance, :distance)}, state}
  end

  defp code_lengths(state, count) do
    {lengths, state} =
      Enum.reduce(Enum.take(@code_order, count), {%{}, state}, fn symbol, {acc, scanner} ->
        {length, scanner} = read(scanner, 3)
        {Map.put(acc, symbol, length), scanner}
      end)

    {Enum.map(0..18, &Map.get(lengths, &1, 0)), state}
  end

  defp expand_lengths(state, _, 0, accumulator), do: {Enum.reverse(accumulator), state}

  defp expand_lengths(state, code_tree, remaining, accumulator) do
    {code, state} = symbol(state, code_tree)
    {value, count, state} = length_repeat(state, code, accumulator)

    if count > remaining, do: fail(:deflate_invalid_tree)

    expand_lengths(
      state,
      code_tree,
      remaining - count,
      List.duplicate(value, count) ++ accumulator
    )
  end

  defp length_repeat(state, code, _) when code in 0..15, do: {code, 1, state}
  defp length_repeat(_, 16, []), do: fail(:deflate_invalid_tree)

  defp length_repeat(state, 16, [previous | _]) do
    {extra, state} = read(state, 2)
    {previous, extra + 3, state}
  end

  defp length_repeat(state, 17, _) do
    {extra, state} = read(state, 3)
    {0, extra + 3, state}
  end

  defp length_repeat(state, 18, _) do
    {extra, state} = read(state, 7)
    {0, extra + 11, state}
  end

  defp tree(lengths, type) do
    counts = lengths |> Enum.frequencies() |> Map.delete(0)

    if map_size(counts) == 0 do
      if type == :distance, do: :empty, else: fail(:deflate_invalid_tree)
    else
      build_tree(lengths, counts, type)
    end
  end

  defp build_tree(lengths, counts, type) do
    widths = Map.keys(counts)
    maximum = Enum.max(widths)
    minimum = Enum.min(widths)
    check_tree(counts, type, maximum)

    {_, starting_codes} =
      Enum.reduce(1..maximum, {0, %{}}, fn width, {previous, acc} ->
        code = (previous + Map.get(counts, width - 1, 0)) <<< 1
        {code, Map.put(acc, width, code)}
      end)

    {table, _} =
      lengths
      |> Enum.with_index()
      |> Enum.reduce({%{}, starting_codes}, &assign_code/2)

    %{table: table, minimum: minimum, maximum: maximum}
  end

  defp check_tree(counts, type, maximum) do
    left =
      Enum.reduce(1..maximum, 1, fn width, slots ->
        count = slots * 2 - Map.get(counts, width, 0)
        if count < 0, do: fail(:deflate_invalid_tree), else: count
      end)

    if left != 0 and not (maximum == 1 and type != :code and left == 1),
      do: fail(:deflate_invalid_tree)
  end

  defp assign_code({0, _}, acc), do: acc

  defp assign_code({width, value}, {table, next_codes}) do
    code = Map.fetch!(next_codes, width)
    reversed = reverse(code, width, 0)
    {Map.put(table, {width, reversed}, value), Map.put(next_codes, width, code + 1)}
  end

  defp reverse(_, 0, acc), do: acc
  defp reverse(code, width, acc), do: reverse(code >>> 1, width - 1, (acc <<< 1) + band(code, 1))

  defp symbol(_, :empty), do: fail(:deflate_invalid_tree)

  defp symbol(state, tree) do
    state = charge(state)
    available = min(tree.maximum, bit_size(state.bytes) - state.pos)

    if available < tree.minimum, do: fail(:deflate_truncated)

    {value, _} = read(state, available)

    case lookup(tree.table, tree.minimum, available, value) do
      {symbol, width} -> {symbol, %{state | pos: state.pos + width}}
      nil when available < tree.maximum -> fail(:deflate_truncated)
      nil -> fail(:deflate_invalid_code)
    end
  end

  defp lookup(_, width, limit, _) when width > limit, do: nil

  defp lookup(table, width, limit, value) do
    case Map.fetch(table, {width, band(value, (1 <<< width) - 1)}) do
      {:ok, symbol} -> {symbol, width}
      :error -> lookup(table, width + 1, limit, value)
    end
  end

  defp compressed_block(state, {literal_tree, _} = trees) do
    {code, state} = symbol(state, literal_tree)

    case code do
      literal when literal < 256 ->
        compressed_block(
          %{state | output: state.output + 1, literal_count: state.literal_count + 1},
          trees
        )

      256 ->
        state

      match when match <= 285 ->
        compressed_block(match(state, match, trees), trees)

      _ ->
        fail(:deflate_reserved_symbol)
    end
  end

  defp match(state, code, {_, distance_tree}) do
    {length, state} = match_length(state, code)
    {distance_code, state} = symbol(state, distance_tree)
    {distance, state} = match_distance(state, distance_code)

    if distance > state.output, do: fail(:deflate_invalid_distance)

    %{state | output: state.output + length, match_count: state.match_count + 1}
  end

  defp match_length(state, code) do
    extra_bits = if code in 265..284, do: div(code - 265, 4) + 1, else: 0
    {extra, state} = read(state, extra_bits)
    {elem(@lengths, code - 257) + extra, state}
  end

  defp match_distance(state, code) when code in 0..3, do: {code + 1, state}

  defp match_distance(state, code) when code in 4..29 do
    bits = div(code, 2) - 1
    base = 1 + ((2 + band(code, 1)) <<< bits)
    {extra, state} = read(state, bits)
    {base + extra, state}
  end

  defp match_distance(_, _), do: fail(:deflate_reserved_symbol)

  defp read(state, 0), do: {0, state}

  defp read(%{bytes: bytes, pos: pos} = state, width) when pos + width <= bit_size(bytes) do
    start = div(pos, 8)
    shift = rem(pos, 8)
    count = div(shift + width + 7, 8)
    value = :binary.decode_unsigned(binary_part(bytes, start, count), :little)
    {band(value >>> shift, (1 <<< width) - 1), %{state | pos: pos + width}}
  end

  defp read(_, _), do: fail(:deflate_truncated)

  defp charge(%{remaining: 0}), do: fail(:deflate_symbol_limit)
  defp charge(state), do: %{state | remaining: state.remaining - 1}

  defp fail(reason), do: throw({:deflate_error, reason})
end
