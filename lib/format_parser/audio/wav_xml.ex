defmodule FormatParser.Audio.WAVXML do
  @moduledoc false
  import FormatParser.Audio.WAVChunks, only: [uint: 2]
  @max_records 4096

  @doc "Reads BW64 XML compression and timed XML segment descriptors without expanding compressed data."
  @spec parse(binary(), binary(), :little | :big) :: map() | :invalid
  def parse("bxml", <<kind::binary-size(2), body::binary>>, endian),
    do: xml_body(uint(kind, endian), body)

  def parse("sxml", <<kind::binary-size(2), table_size::binary-size(8), rest::binary>>, endian) do
    table_size = uint(table_size, endian)
    kind = uint(kind, endian)

    if table_size >= 4 and table_size <= byte_size(rest) do
      <<count::binary-size(4), table::binary-size(^table_size - 4), tail::binary>> = rest
      count = uint(count, endian)
      {segments, complete} = segments(table, count, kind, endian, [])

      %{
        compression: compression(kind),
        compression_id: kind,
        table_size: table_size,
        segment_count: count,
        segments: segments,
        segments_complete: complete,
        alignment_points: alignments(tail, endian)
      }
    else
      :invalid
    end
  end

  def parse(_, _, _), do: :invalid

  defp segments(<<>>, 0, _, _, acc), do: {Enum.reverse(acc), true}
  defp segments(_, 0, _, _, acc), do: {Enum.reverse(acc), false}
  defp segments(_, _, _, _, acc) when length(acc) >= @max_records, do: {Enum.reverse(acc), false}

  defp segments(
         <<size::binary-size(4), samples::binary-size(4), rest::binary>>,
         count,
         kind,
         endian,
         acc
       ) do
    size = uint(size, endian)

    if size <= byte_size(rest) do
      <<body::binary-size(^size), tail::binary>> = rest
      entry = Map.merge(xml_body(kind, body), %{size: size, sample_count: uint(samples, endian)})
      segments(tail, count - 1, kind, endian, [entry | acc])
    else
      {Enum.reverse(acc), false}
    end
  end

  defp segments(_, _, _, _, acc), do: {Enum.reverse(acc), false}

  defp alignments(<<>>, _), do: nil

  defp alignments(<<count::binary-size(4), rest::binary>>, endian) do
    count = uint(count, endian)
    n = min(min(count, div(byte_size(rest), 16)), @max_records)

    entries =
      for <<offset::binary-size(8), sample::binary-size(8) <- binary_part(rest, 0, n * 16)>>,
        do: %{byte_offset: uint(offset, endian), sample_offset: uint(sample, endian)}

    %{declared_count: count, entries: entries, complete: n == count and n * 16 == byte_size(rest)}
  end

  defp alignments(_, _), do: :invalid

  defp xml_body(0, body), do: %{compression_id: 0, compression: :none, xml: body}

  defp xml_body(kind, body),
    do: %{compression_id: kind, compression: compression(kind), compressed_data: body}

  defp compression(0), do: :none
  defp compression(1), do: :gzip
  defp compression(_), do: :unknown
end
