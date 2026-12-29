defmodule FormatParser.Archive.TarFields do
  @moduledoc "Bounded TAR numeric, string, checksum and extent primitives."
  import Bitwise
  alias FormatParser.Archive.ZIPFields
  @max_number 0x7FFFFFFFFFFFFFFF

  @doc "Reads an octal field or GNU/BSD base-256 signed numeric field."
  @spec number(binary()) :: {:ok, integer(), atom()} | :error
  def number(<<first, rest::binary>>) when band(first, 128) != 0 do
    bits = bit_size(rest) + 7
    value = :binary.decode_unsigned(<<band(first, 127), rest::binary>>)
    value = if band(first, 64) != 0, do: value - bsl(1, bits), else: value

    if value >= -@max_number - 1 and value <= @max_number,
      do: {:ok, value, :base256},
      else: :error
  end

  def number(bytes) do
    trimmed = bytes |> trim_number() |> trim_number_end()
    if trimmed == <<>>, do: {:ok, 0, :blank}, else: octal(trimmed, 0)
  end

  defp trim_number(<<byte, rest::binary>>) when byte in [0, 32], do: trim_number(rest)
  defp trim_number(bytes), do: bytes
  defp trim_number_end(<<>>), do: <<>>

  defp trim_number_end(bytes) do
    if :binary.last(bytes) in [0, 32],
      do: trim_number_end(binary_part(bytes, 0, byte_size(bytes) - 1)),
      else: bytes
  end

  defp octal(<<>>, value), do: {:ok, value, :octal}

  defp octal(<<digit, rest::binary>>, value)
       when digit in ?0..?7 and value <= div(@max_number - 7, 8),
       do: octal(rest, value * 8 + digit - ?0)

  defp octal(_, _), do: :error

  @doc "Reads a NUL-terminated header field; invalid UTF-8 is preserved as Latin-1 text."
  @spec text(binary()) :: {binary(), atom()}
  def text(bytes) do
    [value | _] = :binary.split(bytes, <<0>>)

    if String.valid?(value),
      do: {:binary.copy(value), :utf8},
      else: {:unicode.characters_to_binary(value, :latin1, :utf8), :latin1_fallback}
  end

  @doc "Returns unsigned and legacy signed byte sums with checksum field treated as spaces."
  @spec checksum(binary()) :: {:ok, map()} | :error
  def checksum(<<before::binary-size(148), field::binary-size(8), rest::binary-size(356)>>) do
    with {:ok, declared, _} <- number(field) do
      values = :binary.bin_to_list(before <> rest)
      unsigned = Enum.sum(values) + 8 * 32

      signed = Enum.reduce(values, 8 * 32, &signed_byte_sum/2)

      kind =
        cond do
          declared == unsigned -> :unsigned
          declared == signed -> :signed_legacy
          true -> :invalid
        end

      {:ok,
       %{
         declared: declared,
         unsigned: unsigned,
         signed: signed,
         valid: kind != :invalid,
         kind: kind
       }}
    end
  end

  def checksum(_), do: :error

  defp signed_byte_sum(byte, acc) when byte >= 128, do: acc + byte - 256
  defp signed_byte_sum(byte, acc), do: acc + byte

  @doc "Returns a timestamp for a supported signed Unix epoch value."
  @spec unix_time(integer()) :: DateTime.t() | nil
  def unix_time(seconds), do: ZIPFields.unix_time(seconds)

  @doc "Rounds a stored member size up to a 512-byte record."
  @spec padded(non_neg_integer()) :: non_neg_integer()
  def padded(size), do: div(size + 511, 512) * 512

  @doc "Describes risky archive paths without resolving them."
  @spec path_issues(binary()) :: list()
  def path_issues(name), do: ZIPFields.path_issues(name)

  @doc "Reads a sparse-map pair from two 12-byte numeric fields."
  @spec sparse_pair(binary()) :: {:ok, map() | nil} | :error
  def sparse_pair(<<offset::binary-size(12), size::binary-size(12)>>) do
    with {:ok, start, start_format} when start >= 0 <- number(offset),
         {:ok, count, count_format} when count >= 0 <- number(size) do
      if start_format == :blank and count_format == :blank,
        do: {:ok, nil},
        else: {:ok, %{offset: start, size: count}}
    else
      _ -> :error
    end
  end

  def sparse_pair(_), do: :error
end
