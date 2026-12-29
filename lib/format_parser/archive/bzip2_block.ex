defmodule FormatParser.Archive.Bzip2Block do
  @moduledoc """
  Bounded bit-level Bzip2 block reader (Huffman, selector/byte MTF and RLE2).

  Returns the precise bit boundary and one bounded, transient Burrows–Wheeler
  transformed block. It neither inverse-transforms the block nor expands RLE1.
  The caller must discard the transformed bytes rather than include them in
  public metadata.
  """

  import Bitwise

  @marker 0x314159265359
  @max_block 900_000
  @max_work 2_000_000
  @group_size 50

  @doc "Read one block at its exact marker bit offset, under block/work ceilings."
  @spec scan(binary(), non_neg_integer(), pos_integer(), non_neg_integer()) ::
          {:ok, map()} | {:error, atom()}
  def scan(bytes, offset, block_limit, work_limit)
      when is_binary(bytes) and is_integer(offset) and offset >= 0 and
             is_integer(block_limit) and block_limit in 1..@max_block and
             is_integer(work_limit) and work_limit > 0 do
    budget = min(work_limit, @max_work)

    state = %{
      bytes: bytes,
      pos: offset,
      remaining: budget,
      limit: block_limit,
      mtf: <<>>,
      bwt: [],
      bwt_size: 0,
      trees: {},
      selectors: [],
      active_tree: nil,
      group_remaining: 0,
      selectors_used: 0,
      mtf_symbols: 0
    }

    {header, state} = block_header(charge(state))
    {alphabet, state} = alphabet(state)
    {groups, selector_count, selectors, state} = selectors(state)
    {trees, state} = huffman_groups(state, groups, byte_size(alphabet) + 2, [])
    header_size_bits = state.pos - offset

    state = %{
      state
      | mtf: alphabet,
        trees: List.to_tuple(trees),
        selectors: selectors
    }

    eob = byte_size(alphabet) + 1
    {symbol, state} = symbol(state)
    state = symbols(state, symbol, eob)
    finish(state, header, byte_size(alphabet), groups, selector_count, header_size_bits, budget)
  catch
    {:bzip2_error, reason} -> {:error, reason}
  end

  def scan(_, _, block_limit, _) when block_limit not in 1..@max_block,
    do: {:error, :bzip2_block_limit}

  def scan(_, _, _, _), do: {:error, :bzip2_work_limit}

  defp block_header(state) do
    {marker, state} = read(state, 48)
    if marker != @marker, do: fail(:bzip2_invalid_block_marker)
    {crc, state} = read(state, 32)
    {randomized, state} = read(state, 1)
    {pointer, state} = read(state, 24)
    {%{crc32: crc, randomized: randomized == 1, original_pointer: pointer}, state}
  end

  defp alphabet(state) do
    {groups, state} = read(state, 16)

    {values, state} =
      Enum.reduce(0..15, {[], state}, fn group, {acc, scanner} ->
        if bit_set?(groups, group) do
          {flags, scanner} = read(scanner, 16)
          {used_bytes(flags, group) ++ acc, scanner}
        else
          {acc, scanner}
        end
      end)

    if values == [], do: fail(:bzip2_empty_alphabet)
    {:binary.list_to_bin(Enum.sort(values)), state}
  end

  defp bit_set?(bits, index), do: band(bits, 1 <<< (15 - index)) != 0

  defp used_bytes(flags, group) do
    for bit <- 0..15, bit_set?(flags, bit), do: group * 16 + bit
  end

  defp selectors(state) do
    {groups, state} = read(state, 3)
    {count, state} = read(state, 15)
    if groups not in 2..6 or count == 0, do: fail(:bzip2_invalid_selectors)
    order = :binary.list_to_bin(Enum.to_list(0..(groups - 1)))
    {values, state} = selector_values(state, count, order, [])
    {groups, count, Enum.reverse(values), state}
  end

  defp selector_values(state, 0, _, acc), do: {acc, state}

  defp selector_values(state, count, order, acc) do
    {index, state} = unary(state, byte_size(order), 0)
    {value, order} = move_to_front(order, index)
    selector_values(state, count - 1, order, [value | acc])
  end

  defp unary(_, limit, index) when index >= limit, do: fail(:bzip2_invalid_selectors)

  defp unary(state, limit, index) do
    {bit, state} = read(charge(state), 1)
    if bit == 0, do: {index, state}, else: unary(state, limit, index + 1)
  end

  defp huffman_groups(state, 0, _, acc), do: {Enum.reverse(acc), state}

  defp huffman_groups(state, groups, count, acc) do
    {start, state} = read(state, 5)
    {lengths, state} = lengths(state, count, start, [])
    tree = build_tree(Enum.reverse(lengths))
    huffman_groups(state, groups - 1, count, [tree | acc])
  end

  defp lengths(state, 0, _, acc), do: {acc, state}

  defp lengths(state, count, previous, acc) do
    {length, state} = adjust_length(state, previous)
    lengths(state, count - 1, length, [length | acc])
  end

  defp adjust_length(_, length) when length not in 1..20, do: fail(:bzip2_invalid_huffman_tree)

  defp adjust_length(state, length) do
    {flag, state} = read(charge(state), 1)

    if flag == 0 do
      {length, state}
    else
      {direction, state} = read(charge(state), 1)
      adjust_length(state, length + if(direction == 0, do: 1, else: -1))
    end
  end

  defp build_tree(lengths) do
    counts = Enum.frequencies(lengths)
    minimum = Enum.min(lengths)
    maximum = Enum.max(lengths)
    check_tree(counts, maximum)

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

  defp check_tree(counts, maximum) do
    Enum.reduce(1..maximum, 1, fn width, slots ->
      count = slots * 2 - Map.get(counts, width, 0)
      if count < 0, do: fail(:bzip2_invalid_huffman_tree), else: count
    end)
  end

  defp assign_code({width, value}, {table, next_codes}) do
    code = Map.fetch!(next_codes, width)
    {Map.put(table, {width, code}, value), Map.put(next_codes, width, code + 1)}
  end

  defp symbol(%{group_remaining: 0, selectors: []}), do: fail(:bzip2_selector_exhausted)

  defp symbol(%{group_remaining: 0, selectors: [index | rest]} = state) do
    symbol(%{
      state
      | group_remaining: @group_size,
        selectors: rest,
        selectors_used: state.selectors_used + 1,
        active_tree: elem(state.trees, index)
    })
  end

  defp symbol(state) do
    state = charge(state)
    tree = state.active_tree
    available = min(tree.maximum, bit_size(state.bytes) - state.pos)

    if available < tree.minimum, do: fail(:bzip2_truncated)

    {value, _} = read(state, available)

    case lookup(tree.table, tree.minimum, available, value) do
      {code, width} -> decoded_symbol(state, code, width)
      nil when available < tree.maximum -> fail(:bzip2_truncated)
      nil -> fail(:bzip2_invalid_huffman_code)
    end
  end

  defp decoded_symbol(state, code, width) do
    {code,
     %{
       state
       | pos: state.pos + width,
         group_remaining: state.group_remaining - 1,
         mtf_symbols: state.mtf_symbols + 1
     }}
  end

  defp lookup(_, width, limit, _) when width > limit, do: nil

  defp lookup(table, width, limit, value) do
    case Map.fetch(table, {width, value >>> (limit - width)}) do
      {:ok, symbol} -> {symbol, width}
      :error -> lookup(table, width + 1, limit, value)
    end
  end

  defp symbols(state, eob, eob), do: state

  defp symbols(state, code, eob) when code in [0, 1] do
    {next, state} = run(state, code, 0, 1)
    symbols(state, next, eob)
  end

  defp symbols(state, code, eob) when code > 1 and code < eob do
    if state.bwt_size >= state.limit, do: fail(:bzip2_block_limit)
    {byte, mtf} = move_to_front(state.mtf, code - 1)

    state = %{state | mtf: mtf, bwt: [byte | state.bwt], bwt_size: state.bwt_size + 1}
    {next, state} = symbol(state)
    symbols(state, next, eob)
  end

  defp symbols(_, _, _), do: fail(:bzip2_invalid_symbol)

  defp run(state, code, total, multiplier) when code in [0, 1] do
    total = total + (code + 1) * multiplier
    if state.bwt_size + total > state.limit, do: fail(:bzip2_block_limit)
    {next, state} = symbol(state)
    run(state, next, total, multiplier * 2)
  end

  defp run(state, next, total, _) do
    bytes = :binary.copy(<<:binary.at(state.mtf, 0)>>, total)
    {next, %{state | bwt: [bytes | state.bwt], bwt_size: state.bwt_size + total}}
  end

  defp move_to_front(mtf, 0), do: {:binary.at(mtf, 0), mtf}

  defp move_to_front(mtf, index) when index > 0 and index < byte_size(mtf) do
    <<prefix::binary-size(^index), byte, tail::binary>> = mtf
    {byte, <<byte, prefix::binary, tail::binary>>}
  end

  defp move_to_front(_, _), do: fail(:bzip2_invalid_mtf_index)

  defp finish(state, header, alphabet_size, groups, selector_count, header_size_bits, budget) do
    if header.original_pointer >= state.bwt_size, do: fail(:bzip2_original_pointer)

    {:ok,
     Map.merge(header, %{
       next_bit: state.pos,
       bwt_size: state.bwt_size,
       bwt: state.bwt |> Enum.reverse() |> IO.iodata_to_binary(),
       huffman_groups: groups,
       selectors: selector_count,
       selectors_used: state.selectors_used,
       alphabet_size: alphabet_size,
       symbols: budget - state.remaining,
       mtf_symbols: state.mtf_symbols,
       header_size_bits: header_size_bits
     })}
  end

  defp read(%{bytes: bytes, pos: pos} = state, width) when pos + width <= bit_size(bytes) do
    start = div(pos, 8)
    shift = rem(pos, 8)
    count = div(shift + width + 7, 8)
    value = :binary.decode_unsigned(binary_part(bytes, start, count), :big)
    trailing = count * 8 - shift - width
    {band(value >>> trailing, (1 <<< width) - 1), %{state | pos: pos + width}}
  end

  defp read(_, _), do: fail(:bzip2_truncated)

  defp charge(%{remaining: 0}), do: fail(:bzip2_work_limit)
  defp charge(state), do: %{state | remaining: state.remaining - 1}

  defp fail(reason), do: throw({:bzip2_error, reason})
end
