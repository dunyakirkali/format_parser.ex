defmodule FormatParser.Archive.XZFields do
  @moduledoc "Canonical XZ variable integers, CRC-checked stream headers/footers and indexes."
  import Bitwise
  alias FormatParser.Archive.ZIPFields
  @magic <<0xFD, "7zXZ", 0>>

  @doc "Reads a canonical XZ VLI (maximum 63 bits and nine bytes)."
  @spec vli(binary()) :: {:ok, non_neg_integer(), binary()} | :error
  def vli(bytes), do: vli(bytes, 0, 0)

  defp vli(<<byte, rest::binary>>, count, value) when count < 9 do
    next = bor(value, bsl(band(byte, 127), count * 7))

    cond do
      byte == 0 and count > 0 -> :error
      byte < 128 -> {:ok, next, rest}
      count < 8 -> vli(rest, count + 1, next)
      true -> :error
    end
  end

  defp vli(_, _, _), do: :error

  @doc "Returns size rounded to a four-byte boundary."
  @spec padded(non_neg_integer()) :: non_neg_integer()
  def padded(size), do: div(size + 3, 4) * 4

  @doc "Checks that padding consists only of zero bytes."
  @spec zero?(binary()) :: boolean()
  def zero?(<<>>), do: true
  def zero?(<<0::64, rest::binary>>), do: zero?(rest)
  def zero?(<<0, rest::binary>>), do: zero?(rest)
  def zero?(_), do: false

  @doc "Reads a supported stream header at an exact byte offset."
  @spec header(binary(), non_neg_integer()) :: {:ok, map()} | {:error, atom()}
  def header(file, offset) do
    case ZIPFields.slice(file, offset, 12) do
      <<@magic::binary, flags::binary-size(2), crc::little-32>> ->
        with {:ok, info} <- flags(flags), true <- :erlang.crc32(flags) == crc do
          {:ok, Map.merge(info, %{offset: offset, header_crc32: crc, header_crc_valid: true})}
        else
          false -> {:error, :invalid_xz_header_crc}
          _ -> {:error, :reserved_xz_stream_flags}
        end

      _ ->
        {:error, :invalid_or_truncated_xz_header}
    end
  end

  @doc "Reads a stream footer ending at an exact byte offset."
  @spec footer(binary(), non_neg_integer()) :: {:ok, map()} | {:error, atom()}
  def footer(file, finish) do
    case ZIPFields.slice(file, finish - 12, 12) do
      <<crc::little-32, data::binary-size(6), "YZ">> ->
        <<backward::little-32, flags::binary-size(2)>> = data

        with true <- :erlang.crc32(data) == crc, {:ok, info} <- flags(flags) do
          {:ok,
           Map.merge(info, %{
             footer_offset: finish - 12,
             footer_crc32: crc,
             footer_crc_valid: true,
             backward_size_raw: backward,
             index_size: (backward + 1) * 4
           })}
        else
          false -> {:error, :invalid_xz_footer_crc}
          _ -> {:error, :reserved_xz_stream_flags}
        end

      _ ->
        {:error, :invalid_or_truncated_xz_footer}
    end
  end

  defp flags(<<0, id>>) when id < 16 do
    type = Map.get(%{0 => :none, 1 => :crc32, 4 => :crc64, 10 => :sha256}, id, :unknown)
    size = if id == 0, do: 0, else: bsl(4, div(id - 1, 3))
    {:ok, %{flags: [0, id], check_id: id, check_type: type, check_size: size}}
  end

  defp flags(_), do: :error

  @doc "Parses a bounded, CRC-checked backwards Index."
  @spec index(binary(), non_neg_integer()) :: {:ok, map()} | {:error, atom()}
  def index(bytes, record_limit)
      when byte_size(bytes) >= 8 and byte_size(bytes) <= 4 * 1024 * 1024 and
             rem(byte_size(bytes), 4) == 0 do
    length = byte_size(bytes) - 4
    <<body::binary-size(length), crc::little-32>> = bytes

    if :erlang.crc32(body) == crc,
      do: index_body(body, crc, record_limit),
      else: {:error, :invalid_xz_index_crc}
  end

  def index(_, _), do: {:error, :invalid_xz_index_size}

  defp index_body(<<0, bytes::binary>>, crc, limit) do
    with {:ok, count, rest} when count <= limit <- vli(bytes),
         {:ok, records, tail} <- records(rest, count, []),
         true <- byte_size(tail) <= 3 and zero?(tail) do
      {:ok,
       %{
         record_count: count,
         records: records,
         index_crc32: crc,
         index_crc_valid: true,
         index_padding: byte_size(tail)
       }}
    else
      {:ok, count, _} when is_integer(count) and count > limit -> {:error, :xz_block_limit}
      _ -> {:error, :invalid_xz_index_records}
    end
  end

  defp index_body(_, _, _), do: {:error, :invalid_xz_index_indicator}

  defp records(bytes, 0, acc), do: {:ok, Enum.reverse(acc), bytes}

  defp records(bytes, count, acc) do
    with {:ok, unpadded, rest} when unpadded > 0 <- vli(bytes),
         {:ok, unpacked, tail} <- vli(rest) do
      records(tail, count - 1, [
        %{unpadded_size: unpadded, padded_size: padded(unpadded), uncompressed_size: unpacked}
        | acc
      ])
    else
      _ -> :error
    end
  end
end
