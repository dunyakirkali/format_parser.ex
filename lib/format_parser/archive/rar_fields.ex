defmodule FormatParser.Archive.RARFields do
  @moduledoc "Bounded RAR header primitives and inert metadata field decoders."
  import Bitwise
  alias FormatParser.Archive.ZIPFields
  alias FormatParser.Document.RTFText

  @doc "Reads an unsigned little-endian seven-bit integer, including permitted padded encodings."
  @spec vint(binary(), pos_integer()) :: {:ok, non_neg_integer(), binary()} | :error
  def vint(bytes, limit \\ 10), do: read_vint(bytes, limit, 0, 0)

  defp read_vint(<<byte, rest::binary>>, limit, shift, acc) when limit > 0 and shift < 64 do
    value = bor(acc, bsl(band(byte, 127), shift))

    cond do
      value > 0xFFFFFFFFFFFFFFFF -> :error
      byte < 128 -> {:ok, value, rest}
      true -> read_vint(rest, limit - 1, shift + 7, value)
    end
  end

  defp read_vint(_, _, _, _), do: :error

  @doc "Reads an optional variable integer."
  @spec optional(binary(), integer(), integer()) ::
          {:ok, non_neg_integer() | nil, binary()} | :error
  def optional(bytes, flags, mask) when band(flags, mask) != 0, do: vint(bytes)
  def optional(bytes, _, _), do: {:ok, nil, bytes}

  @doc "Reads an exact bounded header field."
  @spec take(binary(), non_neg_integer()) :: {:ok, binary(), binary()} | :error
  def take(bytes, length) when length >= 0 and length <= byte_size(bytes) do
    <<value::binary-size(length), rest::binary>> = bytes
    {:ok, value, rest}
  end

  def take(_, _), do: :error

  @doc "Reads a length-prefixed bounded string."
  @spec string(binary()) :: {:ok, binary(), binary()} | :error
  def string(bytes) do
    with {:ok, length, rest} when length <= 4096 <- vint(bytes),
         {:ok, name, tail} <- take(rest, length) do
      {:ok, text(name), tail}
    else
      _ -> :error
    end
  end

  @doc "Decodes a UTF-8 header string, falling back to CP437 for invalid bytes."
  @spec text(binary()) :: binary()
  def text(bytes),
    do: if(String.valid?(bytes), do: :binary.copy(bytes), else: RTFText.decode_bytes(bytes, 437))

  @doc "Tests a header flag."
  @spec flag?(integer(), integer()) :: boolean()
  def flag?(flags, mask), do: band(flags, mask) != 0

  @doc "Describes a compression level."
  @spec method(integer()) :: atom()
  def method(value),
    do: Enum.at([:stored, :fastest, :fast, :normal, :good, :best], value, :unknown)

  @doc "Describes attributes and kind without accessing the named path."
  @spec attributes(integer(), atom(), boolean()) :: map()
  def attributes(raw, host, directory) do
    mode = if host == :unix, do: band(raw, 0xFFFF)

    %{
      raw: raw,
      unix_mode: mode,
      permissions: if(mode, do: band(mode, 0o7777)),
      kind: kind(mode, raw, directory)
    }
  end

  defp kind(_, _, true), do: :directory
  defp kind(mode, _, _) when is_integer(mode) and band(mode, 0xF000) == 0xA000, do: :symlink
  defp kind(mode, _, _) when is_integer(mode) and band(mode, 0xF000) == 0x4000, do: :directory

  defp kind(mode, _, _)
       when is_integer(mode) and band(mode, 0xF000) in [0x1000, 0x2000, 0x6000, 0xC000],
       do: :special

  defp kind(nil, raw, _) when band(raw, 16) != 0, do: :directory
  defp kind(_, _, _), do: :file

  @doc "Reads a DOS local timestamp without inventing a timezone."
  @spec dos_time(integer()) :: NaiveDateTime.t() | nil
  def dos_time(value), do: ZIPFields.dos_time(bsr(value, 16), band(value, 0xFFFF))

  @doc "Reports path concerns without normalizing for access."
  @spec path_issues(binary()) :: list()
  def path_issues(name), do: ZIPFields.path_issues(String.replace(name, "\\", "/"))
end
