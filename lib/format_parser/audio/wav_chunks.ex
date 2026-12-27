defmodule FormatParser.Audio.WAVChunks do
  @moduledoc false

  @max_chunks 4096
  @sentinel 0xFFFFFFFF

  @doc "Walks a RIFF-family WAVE container without interpreting audio samples."
  @spec parse(binary()) :: {map(), [map()], [term()]}
  def parse(<<kind::binary-size(4), size::binary-size(4), "WAVE", data::binary>>) do
    endian = if kind == "RIFX", do: :big, else: :little
    size = uint(size, endian)
    {ds64, ds_warnings} = extended_header(kind, data, size)
    declared = if ds64, do: ds64.riff_size, else: size
    available = byte_size(data)
    length = max(declared - 4, 0)
    bounded = binary_part(data, 0, min(length, available))
    warnings = size_warnings(declared, available) ++ ds_warnings

    state = %{
      endian: endian,
      ds64: ds64,
      first_data: true,
      table: if(ds64, do: ds64.table, else: [])
    }

    {chunks, chunk_warnings} = scan(bounded, 12, state, @max_chunks, [])

    {%{
       container: :binary.copy(kind),
       byte_order: endian,
       riff_size: declared,
       trailing_bytes: max(available - length, 0),
       ds64: ds64
     }, chunks, warnings ++ chunk_warnings}
  end

  @doc "Reads nested RIFF list entries with their absolute offsets."
  @spec list(binary(), non_neg_integer(), :little | :big) :: {[map()], [term()]}
  def list(data, offset, endian) do
    scan(data, offset, %{endian: endian, ds64: nil, first_data: true, table: []}, 1024, [])
  end

  @doc "Decodes an unsigned RIFF integer."
  @spec uint(binary(), :little | :big) :: non_neg_integer()
  def uint(bytes, endian), do: :binary.decode_unsigned(bytes, endian)

  defp size_warnings(size, available) when size < 4 or size - 4 > available,
    do: [:invalid_or_truncated_riff_size]

  defp size_warnings(size, available) when size - 4 < available, do: [:trailing_bytes]
  defp size_warnings(_, _), do: []

  defp extended_header(kind, data, size) when kind in ["RF64", "BW64"] do
    case data do
      <<"ds64", length::little-32, rest::binary>> when length <= byte_size(rest) ->
        ds64(binary_part(rest, 0, length), size, kind)

      _ ->
        {nil, [:missing_or_truncated_ds64]}
    end
  end

  defp extended_header(_, _, _), do: {nil, []}

  defp ds64(
         <<riff::little-64, data::little-64, samples::little-64, count::little-32, rest::binary>>,
         size,
         kind
       )
       when count <= @max_chunks and count * 12 <= byte_size(rest) do
    table =
      for <<id::binary-size(4), length::little-64 <- binary_part(rest, 0, count * 12)>>,
        do: %{id: :binary.copy(id), size: length}

    {%{
       riff_size: riff,
       data_size: data,
       sample_count: if(kind == "RF64", do: samples),
       compatibility_dummy: if(kind == "BW64", do: samples),
       table: table
     }, if(size == @sentinel, do: [], else: [:invalid_rf64_size_marker])}
  end

  defp ds64(_, _, _), do: {nil, [:invalid_ds64]}

  defp scan(<<>>, _, _, _, acc), do: {Enum.reverse(acc), []}
  defp scan(_, offset, _, 0, acc), do: {Enum.reverse(acc), [{:chunk_count_limit, offset}]}

  defp scan(<<id::binary-size(4), size::binary-size(4), tail::binary>>, offset, state, left, acc) do
    size = uint(size, state.endian)

    case resolve_size(id, size, state) do
      {:ok, length, next} ->
        read_chunk(id, size, length, tail, offset, next, left, acc)

      :error ->
        {Enum.reverse(acc), [{:unresolved_chunk_size, offset}]}
    end
  end

  defp scan(_, offset, _, _, acc), do: {Enum.reverse(acc), [{:truncated_chunk_header, offset}]}

  defp resolve_size("data", @sentinel, %{ds64: ds64, first_data: true} = state)
       when not is_nil(ds64), do: {:ok, ds64.data_size, %{state | first_data: false}}

  defp resolve_size(id, @sentinel, %{ds64: ds64} = state) when not is_nil(ds64) do
    case Enum.split_while(state.table, &(&1.id != id)) do
      {before, [entry | after_entries]} ->
        {:ok, entry.size, %{state | table: before ++ after_entries}}

      _ ->
        :error
    end
  end

  defp resolve_size(id, size, state) do
    {:ok, size, if(id == "data", do: %{state | first_data: false}, else: state)}
  end

  defp read_chunk(id, size, length, tail, offset, state, left, acc) do
    available = min(length, byte_size(tail))

    chunk = %{
      id: :binary.copy(id),
      offset: offset,
      data_offset: offset + 8,
      declared_size: size,
      size: length,
      available_size: available,
      complete: available == length,
      payload: binary_part(tail, 0, available)
    }

    padded = length + rem(length, 2)

    cond do
      length > byte_size(tail) ->
        {Enum.reverse([chunk | acc]), [{:truncated_chunk, offset}]}

      padded > byte_size(tail) ->
        {Enum.reverse([chunk | acc]), [{:missing_chunk_padding, offset}]}

      true ->
        rest = binary_part(tail, padded, byte_size(tail) - padded)
        scan(rest, offset + 8 + padded, state, left - 1, [chunk | acc])
    end
  end
end
