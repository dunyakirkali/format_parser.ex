defmodule FormatParser.Archive.ZstdSeek do
  @moduledoc "Bounded Zstandard seekable-format footer and frame table metadata."
  import Bitwise
  alias FormatParser.Archive.ZIPFields
  @magic 0x8F92EAB1
  @max_entries 1024

  @doc "Inspects only the terminal seekable skippable frame and checks its offsets against parsed frames."
  @spec parse(binary(), [map()]) :: nil | map()
  def parse(file, frames) do
    case List.last(frames) do
      %{type: :skippable, magic: 0x184D2A5E, end_offset: finish} = frame
      when finish == byte_size(file) ->
        footer(file, frame, Enum.drop(frames, -1))

      _ ->
        nil
    end
  end

  defp footer(file, frame, frames) do
    case ZIPFields.slice(file, frame.end_offset - 9, 9) do
      <<count::little-32, descriptor, @magic::little-32>> when frame.payload_size >= 9 ->
        table(file, frame, frames, count, descriptor)

      _ ->
        nil
    end
  end

  defp table(file, frame, frames, count, descriptor) do
    checksum = (descriptor &&& 128) != 0
    width = if checksum, do: 12, else: 8

    info = %{
      offset: frame.offset,
      entry_count: count,
      checksum_flag: checksum,
      reserved_bits: descriptor &&& 124,
      unused_bits: descriptor &&& 3,
      entries: [],
      valid: false
    }

    cond do
      info.reserved_bits != 0 ->
        Map.put(info, :error, :reserved_seek_table_flags)

      count > @max_entries ->
        Map.put(info, :error, :seek_table_entry_limit)

      frame.payload_size != count * width + 9 ->
        Map.put(info, :error, :invalid_seek_table_size)

      true ->
        data = ZIPFields.slice(file, frame.data_offset, count * width)
        entries = entries(data, checksum, 0, 0, [])
        entries = annotate(entries, frames)

        Map.merge(info, %{
          entries: entries,
          valid: matches?(entries, frames, frame.offset),
          checksum_verified: checked?(entries, checksum)
        })
    end
  end

  defp entries(<<>>, _, _, _, acc), do: Enum.reverse(acc)

  defp entries(
         <<compressed::little-32, size::little-32, rest::binary>>,
         checksum,
         offset,
         output,
         acc
       ) do
    {hash, tail} = take_hash(rest, checksum)

    entry = %{
      offset: offset,
      compressed_size: compressed,
      uncompressed_offset: output,
      uncompressed_size: size,
      checksum: hash
    }

    entries(tail, checksum, offset + compressed, output + size, [entry | acc])
  end

  defp take_hash(<<hash::little-32, tail::binary>>, true), do: {hash, tail}
  defp take_hash(tail, false), do: {nil, tail}

  defp annotate(entries, frames) do
    frames_by_offset = Map.new(frames, &{&1.offset, &1})

    Enum.map(entries, fn entry ->
      frame = Map.get(frames_by_offset, entry.offset, %{})
      hash = Map.get(frame, :content_hash32)

      verified =
        if is_integer(hash) and is_integer(entry.checksum), do: hash == entry.checksum, else: nil

      Map.put(entry, :checksum_verified, verified)
    end)
  end

  defp checked?(_, false), do: nil
  defp checked?(entries, true), do: Enum.all?(entries, &(&1.checksum_verified == true))

  defp matches?(entries, frames, finish) do
    length(entries) == length(frames) and
      Enum.zip(entries, frames)
      |> Enum.all?(fn {entry, frame} -> matches_entry?(entry, frame) end) and
      Enum.sum(Enum.map(entries, & &1.compressed_size)) == finish
  end

  defp matches_entry?(entry, frame) do
    entry.offset == frame.offset and entry.compressed_size == frame.length and
      compatible?(entry.uncompressed_size, declared_size(frame)) and
      compatible?(entry.checksum, Map.get(frame, :content_hash32))
  end

  defp compatible?(nil, _), do: true
  defp compatible?(_, nil), do: true
  defp compatible?(a, b), do: a == b
  defp declared_size(%{type: :skippable}), do: 0
  defp declared_size(frame), do: Map.get(frame, :uncompressed_size) || frame.content_size
end
