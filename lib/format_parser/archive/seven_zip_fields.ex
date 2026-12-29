defmodule FormatParser.Archive.SevenZipFields do
  @moduledoc "Bounded 7z header integer, vector, property and digest primitives."
  import Bitwise

  @doc "Reads the 7z prefix-length unsigned 64-bit integer representation."
  @spec uint(binary()) :: {:ok, non_neg_integer(), binary()} | :error
  def uint(<<first, rest::binary>>), do: uint(first, rest, 0, 0x80)
  def uint(_), do: :error

  defp uint(first, rest, count, mask) when band(first, mask) == 0 or count == 8 do
    with {:ok, low, tail} <- take(rest, count) do
      {:ok, bsl(band(first, max(mask - 1, 0)), count * 8) + :binary.decode_unsigned(low, :little),
       tail}
    end
  end

  defp uint(first, rest, count, mask), do: uint(first, rest, count + 1, bsr(mask, 1))

  @doc "Reads a bounded unsigned integer."
  @spec limited(binary(), non_neg_integer()) :: {:ok, non_neg_integer(), binary()} | :error
  def limited(bytes, limit) do
    case uint(bytes) do
      {:ok, value, rest} when value <= limit -> {:ok, value, rest}
      _ -> :error
    end
  end

  @doc "Reads an exact in-bounds byte range."
  @spec take(binary(), non_neg_integer()) :: {:ok, binary(), binary()} | :error
  def take(bytes, length) when length >= 0 and length <= byte_size(bytes) do
    <<value::binary-size(length), rest::binary>> = bytes
    {:ok, value, rest}
  end

  def take(_, _), do: :error

  @doc "Reads a length-prefixed bounded byte range."
  @spec bytes(binary(), non_neg_integer()) :: {:ok, binary(), binary()} | :error
  def bytes(data, limit) do
    with {:ok, length, rest} <- limited(data, limit), do: take(rest, length)
  end

  @doc "Reads exactly count elements using a bounded field decoder."
  @spec vector(binary(), non_neg_integer(), (binary() -> {:ok, term(), binary()} | :error)) ::
          {:ok, list(), binary()} | :error
  def vector(data, count, decoder) when count >= 0 and count <= 8192,
    do: vector(data, count, decoder, [])

  def vector(_, _, _), do: :error
  defp vector(data, 0, _, acc), do: {:ok, Enum.reverse(acc), data}

  defp vector(data, count, decoder, acc) do
    with {:ok, value, rest} <- decoder.(data), do: vector(rest, count - 1, decoder, [value | acc])
  end

  @doc "Reads MSB-first Boolean bits, discarding the final padding bits."
  @spec bits(binary(), non_neg_integer()) :: {:ok, [boolean()], binary()} | :error
  def bits(data, count) when count <= 8192 do
    with {:ok, mask, rest} <- take(data, div(count + 7, 8)) do
      {:ok, Enum.take(for(<<bit::1 <- mask>>, do: bit == 1), count), rest}
    end
  end

  def bits(_, _), do: :error

  @doc "Reads a vector of defined flags."
  @spec defined(binary(), non_neg_integer()) :: {:ok, [boolean()], binary()} | :error
  def defined(<<1, rest::binary>>, count), do: {:ok, List.duplicate(true, count), rest}
  def defined(<<0, rest::binary>>, count), do: bits(rest, count)
  def defined(_, _), do: :error

  @doc "Reads optional digests according to definition flags."
  @spec digests(binary(), non_neg_integer()) :: {:ok, list(), binary()} | :error
  def digests(data, count) do
    with {:ok, definitions, rest} <- defined(data, count), do: values(rest, definitions, 4)
  end

  @doc "Reads a fixed-width value for each defined vector element."
  @spec values(binary(), [boolean()], pos_integer()) :: {:ok, list(), binary()} | :error
  def values(data, definitions, width), do: values(data, definitions, width, [])
  defp values(data, [], _, acc), do: {:ok, Enum.reverse(acc), data}
  defp values(data, [false | flags], width, acc), do: values(data, flags, width, [nil | acc])

  defp values(data, [true | flags], width, acc) do
    with {:ok, raw, rest} <- take(data, width),
         do: values(rest, flags, width, [:binary.decode_unsigned(raw, :little) | acc])
  end

  @doc "Reads uniquely identified length-delimited metadata property records."
  @spec properties(binary()) :: {:ok, map(), binary()} | :error
  def properties(data), do: properties(data, %{}, 256)
  defp properties(<<0, rest::binary>>, acc, _), do: {:ok, acc, rest}

  # Padding is repeatable and contains no metadata.
  defp properties(<<25, rest::binary>>, acc, remaining) when remaining > 0 do
    with {:ok, _, tail} <- bytes(rest, 2_097_152),
         do: properties(tail, acc, remaining - 1)
  end

  defp properties(<<id, rest::binary>>, acc, remaining)
       when remaining > 0 and not is_map_key(acc, id) do
    with {:ok, raw, tail} <- bytes(rest, 2_097_152),
         do: properties(tail, Map.put(acc, id, raw), remaining - 1)
  end

  defp properties(_, _, _), do: :error
end
