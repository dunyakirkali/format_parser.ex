defmodule FormatParser.Image.JXLFrameIndex do
  @moduledoc false
  import Bitwise

  @max_entries 4096

  @doc "Reads the optional JPEG XL animation frame index without following offsets."
  @spec parse(binary()) :: {map(), [term()]}
  def parse(data) do
    with {:ok, count, <<numerator::32, denominator::32, remaining::binary>>} <- varint(data),
         true <- count <= @max_entries,
         {:ok, entries, trailing} <- entries(remaining, count, 0, []) do
      warnings = if trailing == <<>>, do: [], else: [:trailing_frame_index_bytes]

      warnings =
        if numerator == 0 or denominator == 0,
          do: [:invalid_frame_index_timebase | warnings],
          else: warnings

      {%{
         kind: :frame_index,
         frame_index: %{
           indexed_frame_count: count,
           timebase_numerator: numerator,
           timebase_denominator: denominator,
           entries: entries,
           trailing_byte_count: byte_size(trailing)
         }
       }, warnings}
    else
      false -> {%{kind: :frame_index}, [:frame_index_limit]}
      _ -> {%{kind: :frame_index}, [:invalid_frame_index]}
    end
  end

  defp entries(data, 0, _, acc), do: {:ok, Enum.reverse(acc), data}

  defp entries(data, left, offset, acc) do
    with {:ok, delta, data} <- varint(data),
         {:ok, ticks, data} <- varint(data),
         {:ok, frame_count, data} <- varint(data) do
      offset = offset + delta

      entry = %{
        offset_delta: delta,
        codestream_offset: offset,
        time_ticks: ticks,
        frame_count: frame_count
      }

      entries(data, left - 1, offset, [entry | acc])
    end
  end

  defp varint(data), do: varint(data, 0, 0)

  defp varint(<<0::1, chunk::7, rest::binary>>, shift, acc) when shift <= 56,
    do: {:ok, acc ||| chunk <<< shift, rest}

  defp varint(<<1::1, chunk::7, rest::binary>>, shift, acc) when shift < 56,
    do: varint(rest, shift + 7, acc ||| chunk <<< shift)

  defp varint(_, _, _), do: :error
end
