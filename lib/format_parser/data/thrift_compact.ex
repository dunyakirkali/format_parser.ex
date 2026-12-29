defmodule FormatParser.Data.ThriftCompact do
  @moduledoc """
  Bounded, schema-independent Apache Thrift Compact Protocol struct reader.

  Reads field IDs, primitive and collection values, and nested structs without
  executing anything. Structs become integer-keyed maps, lists/sets become
  lists, and protocol maps become ordered lists of key/value pairs. Binary
  values remain binary (including non-UTF-8 data); callers select and sanitize
  only values relevant to their metadata schema.
  """

  import Bitwise

  @max_input 8 * 1024 * 1024
  @max_binary 1024 * 1024
  @max_tokens 100_000
  @max_depth 32

  @doc "Read one Compact Protocol struct and report its exact consumed byte count."
  @spec read(binary()) :: {:ok, map(), non_neg_integer()} | {:error, atom()}
  def read(bytes) when is_binary(bytes) and byte_size(bytes) <= @max_input do
    {fields, state} = struct_fields(%{bytes: bytes, tokens: @max_tokens}, 0, 0, %{})
    {:ok, fields, byte_size(bytes) - byte_size(state.bytes)}
  catch
    {:compact_error, reason} -> {:error, reason}
  end

  def read(_), do: {:error, :thrift_input_limit}

  defp struct_fields(state, depth, previous, fields) do
    check_depth(depth)
    {header, state} = byte(state)

    if header == 0 do
      {fields, state}
    else
      struct_field(charge(state, 1), depth, previous, fields, header)
    end
  end

  defp struct_field(state, depth, previous, fields, header) do
    type = field_type(band(header, 15))
    {id, state} = field_id(state, previous, header >>> 4)

    if Map.has_key?(fields, id), do: fail(:thrift_duplicate_field)

    {value, state} = field_value(state, type, depth)
    struct_fields(state, depth, id, Map.put(fields, id, value))
  end

  defp field_type(type) when type in 1..13, do: type
  defp field_type(0), do: fail(:thrift_invalid_stop)
  defp field_type(_), do: fail(:thrift_unknown_type)

  defp element_type(type) when type in 1..13, do: type
  defp element_type(_), do: fail(:thrift_unknown_type)

  defp field_id(state, _, 0), do: signed(state, 16)

  defp field_id(state, previous, delta) do
    next = previous + delta
    if next in -32_768..32_767, do: {next, state}, else: fail(:thrift_field_id_overflow)
  end

  defp field_value(state, 1, _), do: {true, state}
  defp field_value(state, 2, _), do: {false, state}
  defp field_value(state, type, depth), do: value(state, type, depth)

  defp value(state, type, _) when type in [1, 2] do
    case byte(state) do
      {1, state} -> {true, state}
      {2, state} -> {false, state}
      _ -> fail(:thrift_invalid_boolean)
    end
  end

  defp value(state, 3, _) do
    {byte, state} = byte(state)
    {if(byte >= 128, do: byte - 256, else: byte), state}
  end

  defp value(state, 4, _), do: signed(state, 16)
  defp value(state, 5, _), do: signed(state, 32)
  defp value(state, 6, _), do: signed(state, 64)
  defp value(state, 7, _), do: double(state)
  defp value(state, 8, _), do: binary(state)
  defp value(state, type, depth) when type in [9, 10], do: collection(state, depth + 1)
  defp value(state, 11, depth), do: map(state, depth + 1)
  defp value(state, 12, depth), do: struct_fields(state, depth + 1, 0, %{})

  defp value(state, 13, _) do
    {uuid, state} = take(state, 16)
    {{:uuid, :binary.copy(uuid)}, state}
  end

  defp double(state) do
    {bytes, state} = take(state, 8)
    <<bits::little-64>> = bytes

    value =
      if band(bits >>> 52, 0x7FF) == 0x7FF,
        do: nonfinite(bits),
        else: finite_double(bytes)

    {value, state}
  end

  defp nonfinite(bits) do
    kind =
      cond do
        band(bits, 0xFFFFFFFFFFFFF) != 0 -> :nan
        band(bits >>> 63, 1) == 1 -> :negative_infinity
        true -> :positive_infinity
      end

    %{nonfinite: kind, bits: bits}
  end

  defp finite_double(<<number::little-float-64>>), do: number
  defp finite_double(_), do: fail(:thrift_invalid_double)

  defp binary(state) do
    {length, state} = varuint(state, 32)
    if length > @max_binary, do: fail(:thrift_binary_limit)
    {bytes, state} = take(state, length)
    {:binary.copy(bytes), state}
  end

  defp collection(state, depth) do
    check_depth(depth)
    {header, state} = byte(state)
    type = element_type(band(header, 15))
    {count, state} = collection_size(state, header >>> 4)
    elements(charge(state, count), count, type, depth, [])
  end

  defp collection_size(state, 15), do: varuint(state, 32)
  defp collection_size(state, count), do: {count, state}

  defp elements(state, 0, _, _, acc), do: {Enum.reverse(acc), state}

  defp elements(state, count, type, depth, acc) do
    {element, state} = value(state, type, depth)
    elements(state, count - 1, type, depth, [element | acc])
  end

  defp map(state, depth) do
    check_depth(depth)

    case varuint(state, 32) do
      {0, state} ->
        {[], state}

      {count, state} ->
        {types, state} = byte(charge(state, count * 2))
        key = element_type(types >>> 4)
        value = element_type(band(types, 15))
        pairs(state, count, key, value, depth, [])
    end
  end

  defp pairs(state, 0, _, _, _, acc), do: {Enum.reverse(acc), state}

  defp pairs(state, count, key_type, value_type, depth, acc) do
    {key, state} = value(state, key_type, depth)
    {entry, state} = value(state, value_type, depth)
    pairs(state, count - 1, key_type, value_type, depth, [{key, entry} | acc])
  end

  defp signed(state, bits) do
    {unsigned, state} = varuint(state, bits)
    {bxor(unsigned >>> 1, -band(unsigned, 1)), state}
  end

  defp varuint(state, bits), do: varuint(state, bits, 0, 0)

  defp varuint(state, bits, shift, acc) do
    {byte, state} = byte(state)
    payload = band(byte, 127)

    if shift >= bits or payload >= 1 <<< (bits - shift), do: fail(:thrift_varint_overflow)

    result = bor(acc, payload <<< shift)
    varuint_next(state, bits, shift, byte, payload, result)
  end

  defp varuint_next(_, _, shift, byte, 0, _) when shift > 0 and byte < 128,
    do: fail(:thrift_noncanonical_varint)

  defp varuint_next(state, _, _, byte, _, result) when byte < 128, do: {result, state}

  defp varuint_next(_, bits, shift, _, _, _) when shift + 7 >= bits,
    do: fail(:thrift_varint_overflow)

  defp varuint_next(state, bits, shift, _, _, result), do: varuint(state, bits, shift + 7, result)

  defp byte(%{bytes: <<byte, rest::binary>>} = state), do: {byte, %{state | bytes: rest}}
  defp byte(_), do: fail(:thrift_truncated)

  defp take(%{bytes: bytes} = state, size) when size <= byte_size(bytes) do
    {binary_part(bytes, 0, size),
     %{state | bytes: binary_part(bytes, size, byte_size(bytes) - size)}}
  end

  defp take(_, _), do: fail(:thrift_truncated)

  defp charge(%{tokens: remaining}, count) when count > remaining, do: fail(:thrift_token_limit)
  defp charge(state, count), do: %{state | tokens: state.tokens - count}

  defp check_depth(depth) when depth > @max_depth, do: fail(:thrift_depth_limit)
  defp check_depth(_), do: :ok

  defp fail(reason), do: throw({:compact_error, reason})
end
