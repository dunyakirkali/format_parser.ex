defmodule FormatParser.Archive.SevenZipLZMA do
  @moduledoc """
  Bounded raw LZMA1/LZMA2 decoder for 7z metadata headers.

  Supports the usual literal contexts (lc + lp <= 4), known output lengths,
  and LZMA2 dictionary/probability resets. Does not allocate the advertised
  dictionary size; backreferences must point into already produced output.
  """
  import Bitwise

  @max_output 512 * 1024
  @max_input 2 * 1024 * 1024
  @chunk_size 1024
  @top 1 <<< 24

  @doc "Decodes a raw metadata stream up to the exact bounded output size."
  @spec decode(atom(), binary(), binary(), non_neg_integer()) :: {:ok, binary()} | :error
  def decode(method, properties, compressed, length)
      when method in [:lzma, :lzma1, :lzma2] and is_binary(properties) and
             is_binary(compressed) and byte_size(compressed) <= @max_input and
             is_integer(length) and length >= 0 and length <= @max_output do
    state = decode_stream(method, properties, compressed, length)
    {:ok, output(state)}
  catch
    :invalid_lzma -> :error
  end

  def decode(_, _, _, _), do: :error

  defp decode_stream(method, <<prop, dict::little-32>>, bytes, length)
       when method in [:lzma, :lzma1] do
    state = initial(max(dict, 4096)) |> set_properties(prop) |> init_range(bytes)
    final = decode_until(state, length)
    finish_lzma1(final)
  end

  defp decode_stream(:lzma2, <<prop>>, bytes, length) when prop <= 40 do
    dictionary =
      if prop == 40, do: 0xFFFFFFFF, else: (2 + band(prop, 1)) <<< (div(prop, 2) + 11)

    lzma2_chunks(bytes, initial(dictionary), length, true, true, true)
  end

  defp decode_stream(_, _, _, _), do: invalid()

  defp initial(dictionary) do
    %{
      dictionary: dictionary,
      dictionary_start: 0,
      pos: 0,
      chunks: %{},
      current: <<>>,
      props: nil,
      probabilities: %{},
      lz_state: 0,
      reps: {0, 0, 0, 0},
      bytes: <<>>,
      range: 0,
      code: 0
    }
  end

  defp set_properties(state, prop) when prop < 225 do
    lc = rem(prop, 9)
    lp = rem(div(prop, 9), 5)
    pb = div(prop, 45)

    if lc + lp <= 4,
      do: %{state | props: {lc, lp, pb}},
      else: invalid()
  end

  defp set_properties(_, _), do: invalid()

  defp reset_state(state), do: %{state | probabilities: %{}, lz_state: 0, reps: {0, 0, 0, 0}}

  defp init_range(state, <<0, code::big-32, bytes::binary>>) when code < 0xFFFFFFFF,
    do: %{state | range: 0xFFFFFFFF, code: code, bytes: bytes}

  defp init_range(_, _), do: invalid()

  defp normalize(%{range: range, code: code, bytes: <<byte, bytes::binary>>} = state)
       when range < @top do
    %{state | range: range <<< 8, code: (code <<< 8) + byte, bytes: bytes}
  end

  defp normalize(%{range: range}) when range < @top, do: invalid()
  defp normalize(state), do: state

  defp bit(state, key) do
    state = normalize(state)
    probability = Map.get(state.probabilities, key, 1024)
    bound = (state.range >>> 11) * probability

    {value, range, code, probability} =
      if state.code < bound do
        {0, bound, state.code, probability + ((2048 - probability) >>> 5)}
      else
        {1, state.range - bound, state.code - bound, probability - (probability >>> 5)}
      end

    {value,
     %{
       state
       | range: range,
         code: code,
         probabilities: Map.put(state.probabilities, key, probability)
     }}
  end

  defp direct_bits(state, 0, result), do: {result, state}

  defp direct_bits(state, count, result) do
    state = normalize(state)
    range = state.range >>> 1
    {value, code} = if state.code >= range, do: {1, state.code - range}, else: {0, state.code}
    direct_bits(%{state | range: range, code: code}, count - 1, (result <<< 1) + value)
  end

  defp tree(state, key, bits), do: tree(state, key, bits, 1)
  defp tree(state, _, 0, symbol), do: {symbol, state}

  defp tree(state, key, bits, symbol) do
    {next, state} = bit(state, {key, symbol})
    tree(state, key, bits - 1, (symbol <<< 1) + next)
  end

  defp normal_tree(state, key, bits) do
    {symbol, state} = tree(state, key, bits)
    {symbol - (1 <<< bits), state}
  end

  defp reverse_tree(state, key, bits), do: reverse_tree(state, key, bits, 1, 0, 0)
  defp reverse_tree(state, _, 0, _, _, result), do: {result, state}

  defp reverse_tree(state, key, bits, symbol, shift, result) do
    {next, state} = bit(state, {key, symbol})

    reverse_tree(
      state,
      key,
      bits - 1,
      (symbol <<< 1) + next,
      shift + 1,
      result + (next <<< shift)
    )
  end

  defp decode_until(%{pos: target} = state, target), do: state

  defp decode_until(state, target) do
    {decision, state} = bit(state, {:match, state.lz_state, position_state(state)})

    state =
      if decision == 0,
        do: literal(state),
        else: match(state, target)

    decode_until(state, target)
  end

  defp position_state(%{props: {_, _, pb}} = state),
    do: band(dict_position(state), (1 <<< pb) - 1)

  defp dict_position(state), do: state.pos - state.dictionary_start

  defp literal(state) do
    {lc, lp, _} = state.props
    previous = if dict_position(state) == 0, do: 0, else: byte_at(state, state.pos - 1)
    context = (band(dict_position(state), (1 <<< lp) - 1) <<< lc) + (previous >>> (8 - lc))
    {value, state} = literal_value(state, context)
    new_state = literal_state(state.lz_state)
    append_byte(%{state | lz_state: new_state}, value)
  end

  defp literal_value(%{lz_state: lz_state} = state, context) when lz_state < 7,
    do: normal_tree(state, {:literal, context}, 8)

  defp literal_value(state, context) do
    matched = dictionary_byte(state, elem(state.reps, 0) + 1)
    matched_literal(state, context, matched, 1, 7)
  end

  defp matched_literal(state, _context, _matched, symbol, -1), do: {symbol - 256, state}

  defp matched_literal(state, context, matched, symbol, shift) do
    match_bit = band(matched >>> shift, 1)
    {next, state} = bit(state, {{:literal, context}, 256 + (match_bit <<< 8) + symbol})
    symbol = (symbol <<< 1) + next

    if next == match_bit do
      matched_literal(state, context, matched, symbol, shift - 1)
    else
      {symbol, state} = tree(state, {:literal, context}, shift, symbol)
      {symbol - 256, state}
    end
  end

  defp literal_state(n) when n < 4, do: 0
  defp literal_state(n) when n < 10, do: n - 3
  defp literal_state(n), do: n - 6

  defp match(state, target) do
    {repeat, state} = bit(state, {:rep, state.lz_state})
    {length, distance, state} = if repeat == 0, do: new_match(state), else: repeat_match(state)

    if length <= target - state.pos and distance != 0xFFFFFFFF do
      copy_match(state, distance + 1, length)
    else
      invalid()
    end
  end

  defp new_match(state) do
    {length, state} = match_length(state, :new)
    {distance, state} = match_distance(state, length)
    {r0, r1, r2, _} = state.reps
    lz_state = if state.lz_state < 7, do: 7, else: 10
    {length, distance, %{state | reps: {distance, r0, r1, r2}, lz_state: lz_state}}
  end

  defp repeat_match(state) do
    {choice, state} = bit(state, {:rep_g0, state.lz_state})
    if choice == 0, do: repeat_zero(state), else: repeat_other(state)
  end

  defp repeat_zero(state) do
    {long, state} = bit(state, {:rep0_long, state.lz_state, position_state(state)})

    if long == 0 do
      next_state = if state.lz_state < 7, do: 9, else: 11
      {1, elem(state.reps, 0), %{state | lz_state: next_state}}
    else
      repeat_length(state)
    end
  end

  defp repeat_other(state) do
    {choice, state} = bit(state, {:rep_g1, state.lz_state})
    {index, state} = if choice == 0, do: {1, state}, else: repeat_index(state)
    values = Tuple.to_list(state.reps)
    {distance, rest} = List.pop_at(values, index)
    repeat_length(%{state | reps: List.to_tuple([distance | rest])})
  end

  defp repeat_index(state) do
    {choice, state} = bit(state, {:rep_g2, state.lz_state})
    {choice + 2, state}
  end

  defp repeat_length(state) do
    {length, state} = match_length(state, :repeat)
    next_state = if state.lz_state < 7, do: 8, else: 11
    {length, elem(state.reps, 0), %{state | lz_state: next_state}}
  end

  defp match_length(state, mode) do
    {choice, state} = bit(state, {:length_choice, mode, 0})
    if choice == 0, do: length_tree(state, mode, :low, 3, 2), else: longer_length(state, mode)
  end

  defp longer_length(state, mode) do
    {choice, state} = bit(state, {:length_choice, mode, 1})
    if choice == 0, do: length_tree(state, mode, :mid, 3, 10), else: high_length(state, mode)
  end

  defp length_tree(state, mode, kind, bits, base) do
    {value, state} = normal_tree(state, {:length, mode, kind, position_state(state)}, bits)
    {value + base, state}
  end

  defp high_length(state, mode) do
    {value, state} = normal_tree(state, {:length, mode, :high}, 8)
    {value + 18, state}
  end

  defp match_distance(state, length) do
    {slot, state} = normal_tree(state, {:distance_slot, min(length - 2, 3)}, 6)
    if slot < 4, do: {slot, state}, else: distance_suffix(state, slot)
  end

  defp distance_suffix(state, slot) do
    bits = div(slot, 2) - 1
    base = (2 + band(slot, 1)) <<< bits

    {suffix, state} =
      if slot < 14,
        do: reverse_tree(state, {:distance, slot}, bits),
        else: large_distance(state, bits)

    {base + suffix, state}
  end

  defp large_distance(state, bits) do
    {upper, state} = direct_bits(state, bits - 4, 0)
    {lower, state} = reverse_tree(state, :alignment, 4)
    {(upper <<< 4) + lower, state}
  end

  defp dictionary_byte(state, distance) do
    if distance > 0 and distance <= state.dictionary and distance <= dict_position(state),
      do: byte_at(state, state.pos - distance),
      else: invalid()
  end

  defp byte_at(state, pos) do
    chunk = div(pos, @chunk_size)
    bytes = Map.get(state.chunks, chunk, state.current)
    :binary.at(bytes, rem(pos, @chunk_size))
  end

  defp append_byte(state, byte) do
    current = <<state.current::binary, byte>>

    if byte_size(current) == @chunk_size do
      chunks = Map.put(state.chunks, div(state.pos, @chunk_size), current)
      %{state | pos: state.pos + 1, current: <<>>, chunks: chunks}
    else
      %{state | pos: state.pos + 1, current: current}
    end
  end

  defp copy_match(state, _, 0), do: state

  defp copy_match(state, distance, amount) do
    state = append_byte(state, dictionary_byte(state, distance))
    copy_match(state, distance, amount - 1)
  end

  defp append_raw(state, <<>>), do: state
  defp append_raw(state, <<byte, rest::binary>>), do: append_raw(append_byte(state, byte), rest)

  defp output(state) do
    chunks =
      if map_size(state.chunks) == 0,
        do: [],
        else: Enum.map(0..(map_size(state.chunks) - 1), &Map.fetch!(state.chunks, &1))

    IO.iodata_to_binary([chunks, state.current])
  end

  defp finish_lzma1(state) do
    state = normalize(state)

    if state.code == 0 and state.bytes == <<>> do
      state
    else
      finish_marker(state)
    end
  end

  defp finish_marker(state) do
    {decision, state} = bit(state, {:match, state.lz_state, position_state(state)})
    {repeat, state} = bit(state, {:rep, state.lz_state})
    {length, state} = match_length(state, :new)
    {distance, state} = match_distance(state, length)
    state = normalize(state)

    if decision == 1 and repeat == 0 and distance == 0xFFFFFFFF and state.code == 0 and
         state.bytes == <<>>,
       do: state,
       else: invalid()
  end

  defp lzma2_chunks(<<0>>, %{pos: target} = state, target, _, _, _), do: state

  defp lzma2_chunks(
         <<control, size::big-16, rest::binary>>,
         state,
         target,
         needs_dict,
         needs_props,
         _
       )
       when control in [1, 2] do
    if (control == 1 or !needs_dict) and size + 1 <= target - state.pos do
      {chunk, tail} = take(rest, size + 1)
      state = if control == 1, do: %{state | dictionary_start: state.pos}, else: state

      lzma2_chunks(
        tail,
        append_raw(state, chunk),
        target,
        false,
        needs_props or control == 1,
        true
      )
    else
      invalid()
    end
  end

  defp lzma2_chunks(
         <<control, unpack::big-16, pack::big-16, rest::binary>>,
         state,
         target,
         needs_dict,
         needs_props,
         needs_state
       )
       when control >= 128 do
    reset = control >>> 5
    amount = (band(control, 31) <<< 16) + unpack + 1

    if amount <= target - state.pos and (reset == 7 or !needs_dict) and
         (reset >= 6 or !needs_props) and (reset >= 5 or !needs_state) do
      {state, rest} = reset_chunk(state, reset, rest)
      {chunk, tail} = take(rest, pack + 1)
      decoded = decode_until(init_range(state, chunk), state.pos + amount) |> normalize()
      finish_chunk(decoded)
      lzma2_chunks(tail, decoded, target, false, false, false)
    else
      invalid()
    end
  end

  defp lzma2_chunks(_, _, _, _, _, _), do: invalid()

  defp reset_chunk(state, reset, bytes) do
    state = if reset == 7, do: %{state | dictionary_start: state.pos}, else: state
    state = if reset >= 5, do: reset_state(state), else: state
    if reset >= 6, do: chunk_properties(state, bytes), else: {state, bytes}
  end

  defp chunk_properties(state, <<prop, bytes::binary>>), do: {set_properties(state, prop), bytes}
  defp chunk_properties(_, _), do: invalid()

  defp finish_chunk(%{code: 0, bytes: <<>>}), do: :ok
  defp finish_chunk(_), do: invalid()

  defp take(bytes, length) when length <= byte_size(bytes) do
    {binary_part(bytes, 0, length), binary_part(bytes, length, byte_size(bytes) - length)}
  end

  defp take(_, _), do: invalid()

  defp invalid, do: throw(:invalid_lzma)
end
