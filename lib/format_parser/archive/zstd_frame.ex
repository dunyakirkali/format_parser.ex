defmodule FormatParser.Archive.ZstdFrame do
  @moduledoc "Bounded Zstandard frame headers and exact block extents (RFC 8878)."
  import Bitwise
  alias FormatParser.Archive.ZIPFields

  @doc "Reads a standard frame, without decoding its payload."
  @spec parse(binary(), non_neg_integer(), non_neg_integer()) :: {:ok, map()} | {:error, atom()}
  def parse(file, offset, budget) do
    with {:ok, header} <- header(file, offset),
         {:ok, blocks, finish} <-
           blocks(file, header.blocks_offset, header.max_block_size, budget, []),
         {:ok, checksum, finish} <- checksum(file, finish, header.checksum_flag) do
      {:ok,
       Map.merge(header, %{
         type: :standard,
         offset: offset,
         length: finish - offset,
         end_offset: finish,
         blocks: blocks,
         block_count: length(blocks),
         structural_uncompressed_size: structural_size(blocks),
         checksum: checksum,
         checksum_offset: if(header.checksum_flag, do: finish - 4, else: nil)
       })}
    end
  end

  defp header(file, offset) do
    case ZIPFields.slice(file, offset, 5) do
      <<0xFD2FB528::little-32, descriptor>> when (descriptor &&& 8) == 0 ->
        fields(file, offset + 5, descriptor)

      <<0xFD2FB528::little-32, _>> ->
        {:error, :reserved_frame_flag}

      _ ->
        {:error, :truncated_frame_header}
    end
  end

  defp fields(file, offset, descriptor) do
    single = (descriptor &&& 32) != 0
    size_flag = descriptor >>> 6
    dictionary_bytes = elem({0, 1, 2, 4}, descriptor &&& 3)
    content_bytes = if single and size_flag == 0, do: 1, else: elem({0, 2, 4, 8}, size_flag)

    with {:ok, window, cursor} <- window(file, offset, single),
         {:ok, dictionary, cursor} <- number(file, cursor, dictionary_bytes),
         {:ok, size, cursor} <- number(file, cursor, content_bytes) do
      size = if content_bytes == 2, do: size + 256, else: size
      window_size = if single, do: size, else: window && window.size

      {:ok,
       %{
         descriptor: descriptor,
         single_segment: single,
         unused_flag: (descriptor &&& 16) != 0,
         content_size_flag: size_flag,
         checksum_flag: (descriptor &&& 4) != 0,
         dictionary_id_flag: descriptor &&& 3,
         dictionary_id: dictionary,
         dictionary_id_bytes: dictionary_bytes,
         content_size_bytes: content_bytes,
         content_size: size,
         window_descriptor: window,
         window_size: window_size,
         max_block_size: min(window_size, 131_072),
         header_size: cursor - offset + 5,
         blocks_offset: cursor
       }}
    end
  end

  defp window(_, offset, true), do: {:ok, nil, offset}

  defp window(file, offset, false) do
    case ZIPFields.slice(file, offset, 1) do
      <<exponent::5, mantissa::3>> ->
        base = 1 <<< (10 + exponent)

        {:ok, %{exponent: exponent, mantissa: mantissa, size: base + div(base, 8) * mantissa},
         offset + 1}

      _ ->
        {:error, :truncated_window_descriptor}
    end
  end

  defp number(_, offset, 0), do: {:ok, nil, offset}

  defp number(file, offset, count) do
    case ZIPFields.slice(file, offset, count) do
      bytes when is_binary(bytes) ->
        {:ok, :binary.decode_unsigned(bytes, :little), offset + count}

      _ ->
        {:error, :truncated_frame_header}
    end
  end

  defp blocks(_, _, _, budget, _) when budget <= 0, do: {:error, :zstd_block_limit}

  defp blocks(file, offset, max, budget, acc) do
    with {:ok, block} <- block(file, offset, max) do
      acc = [block | acc]

      if block.last,
        do: {:ok, Enum.reverse(acc), block.end_offset},
        else: blocks(file, block.end_offset, max, budget - 1, acc)
    end
  end

  defp block(file, offset, max) do
    case ZIPFields.slice(file, offset, 3) do
      <<value::little-24>> ->
        type = elem({:raw, :rle, :compressed, :reserved}, value >>> 1 &&& 3)
        size = value >>> 3
        stored = if type == :rle, do: 1, else: size
        extent(file, offset, max, type, size, stored, (value &&& 1) != 0)

      _ ->
        {:error, :truncated_block_header}
    end
  end

  defp extent(_, _, _, :reserved, _, _, _), do: {:error, :reserved_block_type}
  defp extent(_, _, max, _, size, _, _) when size > max, do: {:error, :invalid_block_size}

  defp extent(file, offset, _, type, size, stored, last) do
    finish = offset + 3 + stored

    if finish <= byte_size(file) do
      {:ok,
       %{
         type: type,
         size: size,
         stored_size: stored,
         offset: offset,
         data_offset: offset + 3,
         end_offset: finish,
         last: last,
         decompressed_size: if(type == :compressed, do: nil, else: size)
       }}
    else
      {:error, :truncated_block_payload}
    end
  end

  defp structural_size(blocks) do
    if Enum.all?(blocks, &is_integer(&1.decompressed_size)),
      do: Enum.sum(Enum.map(blocks, & &1.decompressed_size)),
      else: nil
  end

  defp checksum(_, offset, false), do: {:ok, nil, offset}
  defp checksum(file, offset, true), do: number(file, offset, 4)
end
