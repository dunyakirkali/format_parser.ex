defmodule FormatParser.Audio.ID3Text do
  @moduledoc """
  ID3 text decoding, including aligned UTF-16 terminators and inherited byte order.
  """
  import Bitwise

  @doc "Decodes a four-byte synchsafe size or returns nil for invalid high bits."
  @spec synchsafe(binary()) :: non_neg_integer() | nil
  def synchsafe(<<0::1, a::7, 0::1, b::7, 0::1, c::7, 0::1, d::7>>),
    do: (a <<< 21) + (b <<< 14) + (c <<< 7) + d

  def synchsafe(_), do: nil

  @doc "Reverses ID3 unsynchronisation (FF 00 becomes FF)."
  @spec unsync(binary()) :: binary()
  def unsync(data), do: :binary.replace(data, <<255, 0>>, <<255>>, [:global])

  @doc "Decodes a whole encoded string, leaving invalid text as nil."
  @spec text(binary(), non_neg_integer()) :: binary() | nil
  def text(data, encoding), do: convert(data, encoding, :big)

  @doc "Splits encoded text values on aligned NULs, preserving order."
  @spec values(binary(), non_neg_integer()) :: [binary()] | nil
  def values(data, encoding) do
    case text(data, encoding) do
      nil -> nil
      value -> split_values(value, 256, [])
    end
  end

  defp split_values(_, 0, _), do: nil

  defp split_values(data, left, acc) do
    case :binary.split(data, <<0>>) do
      [value, <<>>] -> Enum.reverse([:binary.copy(value) | acc])
      [value, rest] -> split_values(rest, left - 1, [:binary.copy(value) | acc])
      [value] -> Enum.reverse([:binary.copy(value) | acc])
    end
  end

  @doc "Reads one terminated encoded string, following bytes, and resolved encoding."
  @spec terminated(binary(), non_neg_integer()) ::
          {:ok, binary() | nil, binary(), non_neg_integer()} | :error
  def terminated(data, encoding) when encoding in [1, 2, 4] do
    case utf16_end(data, 0) do
      nil ->
        :error

      n ->
        prefix = binary_part(data, 0, n)
        rest = binary_part(data, n + 2, byte_size(data) - n - 2)
        resolved = endian_encoding(prefix, encoding)
        {:ok, text(prefix, encoding), rest, resolved}
    end
  end

  def terminated(data, encoding) when encoding in [0, 3] do
    case :binary.split(data, <<0>>) do
      [prefix, rest] -> {:ok, text(prefix, encoding), rest, encoding}
      _ -> :error
    end
  end

  def terminated(_, _), do: :error

  defp utf16_end(<<0, 0, _::binary>>, n), do: n
  defp utf16_end(<<_::16, rest::binary>>, n), do: utf16_end(rest, n + 2)
  defp utf16_end(_, _), do: nil

  defp endian_encoding(<<255, 254, _::binary>>, 1), do: 4
  defp endian_encoding(_, 1), do: 2
  defp endian_encoding(_, encoding), do: encoding

  defp convert(data, 0, _), do: unicode(data, :latin1)
  defp convert(<<255, 254, data::binary>>, 1, _), do: unicode(data, {:utf16, :little})
  defp convert(<<254, 255, data::binary>>, 1, _), do: unicode(data, {:utf16, :big})
  defp convert(data, 1, endian), do: unicode(data, {:utf16, endian})
  defp convert(data, 2, _), do: unicode(data, {:utf16, :big})
  defp convert(data, 3, _), do: unicode(data, :utf8)
  defp convert(data, 4, _), do: unicode(data, {:utf16, :little})
  defp convert(_, _, _), do: nil

  defp unicode(data, encoding) do
    case :unicode.characters_to_binary(data, encoding, :utf8) do
      result when is_binary(result) -> :binary.copy(result)
      _ -> nil
    end
  end
end
