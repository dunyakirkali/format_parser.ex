defmodule FormatParser.Image.JXLBits do
  @moduledoc false
  import Bitwise

  @doc "Reads an unsigned field from the little-endian bit stream."
  @spec read({binary(), non_neg_integer()}, non_neg_integer()) ::
          {non_neg_integer(), {binary(), non_neg_integer()}}
  def read({data, pos}, n) when pos + n <= byte_size(data) * 8 do
    shift = rem(pos, 8)
    bytes = div(shift + n + 7, 8)
    value = :binary.decode_unsigned(binary_part(data, div(pos, 8), bytes), :little)
    {value >>> shift &&& (1 <<< n) - 1, {data, pos + n}}
  end

  def read(_, _), do: throw({:jxl_header, :truncated_header})

  @doc "Reads one JPEG XL U32 selector and its optional payload."
  @spec u32({binary(), non_neg_integer()}, tuple()) ::
          {non_neg_integer(), {binary(), non_neg_integer()}}
  def u32(bits, choices) do
    {selector, bits} = read(bits, 2)

    case elem(choices, selector) do
      {width, offset} ->
        {value, bits} = read(bits, width)
        {value + offset, bits}

      constant ->
        {constant, bits}
    end
  end

  @doc "Reads a JPEG XL variable-width enumeration."
  @spec enum({binary(), non_neg_integer()}) :: {non_neg_integer(), {binary(), non_neg_integer()}}
  def enum(bits), do: u32(bits, {0, 1, {4, 2}, {6, 18}})

  @doc "Reads an unsigned 64-bit variable-length field."
  @spec u64({binary(), non_neg_integer()}) :: {non_neg_integer(), {binary(), non_neg_integer()}}
  def u64(bits) do
    case read(bits, 2) do
      {0, bits} ->
        {0, bits}

      {1, bits} ->
        add(bits, 4, 1)

      {2, bits} ->
        add(bits, 8, 17)

      {3, bits} ->
        {value, bits} = read(bits, 12)
        groups(bits, value, 12)
    end
  end

  defp add(bits, n, offset) do
    {value, bits} = read(bits, n)
    {value + offset, bits}
  end

  defp groups(bits, value, shift) do
    case read(bits, 1) do
      {0, bits} ->
        {value, bits}

      {1, bits} when shift == 60 ->
        {part, bits} = read(bits, 4)
        {value ||| part <<< shift, bits}

      {1, bits} ->
        {part, bits} = read(bits, 8)
        groups(bits, value ||| part <<< shift, shift + 8)
    end
  end

  @doc "Reads an IEEE binary16 value, retaining non-finite bit patterns."
  @spec half({binary(), non_neg_integer()}) :: {number() | tuple(), {binary(), non_neg_integer()}}
  def half(bits) do
    {raw, bits} = read(bits, 16)
    sign = if raw >>> 15 == 1, do: -1, else: 1
    exponent = raw >>> 10 &&& 31
    fraction = raw &&& 1023

    value =
      case exponent do
        31 -> {:non_finite, raw}
        0 -> sign * fraction * :math.pow(2, -24)
        _ -> sign * (1024 + fraction) * :math.pow(2, exponent - 25)
      end

    {value, bits}
  end

  @doc "Reads an unaligned length-prefixed name as bytes."
  @spec name({binary(), non_neg_integer()}) :: {binary(), {binary(), non_neg_integer()}}
  def name(bits) do
    {size, bits} = u32(bits, {0, {4, 0}, {5, 16}, {10, 48}})

    {bytes, bits} =
      Enum.map_reduce(List.duplicate(nil, size), bits, fn _, state -> read(state, 8) end)

    {:erlang.list_to_binary(bytes), bits}
  end

  @doc "Advances over opaque extension bits without decoding them."
  @spec skip({binary(), non_neg_integer()}, non_neg_integer()) :: {binary(), non_neg_integer()}
  def skip({data, pos}, count) when pos + count <= byte_size(data) * 8, do: {data, pos + count}
  def skip(_, _), do: throw({:jxl_header, :truncated_extension})
end
