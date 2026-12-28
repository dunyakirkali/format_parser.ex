defmodule FormatParser.Video.ASFIndexes do
  @moduledoc "Bounded ASF simple, presentation-time, media-object and timecode indexes."
  import FormatParser.Video.ASFBinary, only: [take: 2]
  alias FormatParser.Video.ASFObjects

  @doc "Decodes index headers and bounded offset entries; no offsets are followed."
  @spec decode(atom(), binary()) :: map() | nil
  def decode(
        :simple_index,
        <<id::binary-size(16), interval::little-64, max::little-32, count::little-32,
          data::binary>>
      ) do
    available = min(count, div(byte_size(data), 6))
    retained = min(available, 256)

    entries =
      for <<packet::little-32, packets::little-16 <- binary_part(data, 0, retained * 6)>>,
        do: %{packet_number: packet, packet_count: packets}

    %{
      file_id: ASFObjects.guid(id),
      time_interval_100ns: interval,
      max_packet_count: max,
      declared_count: count,
      available_count: available,
      records: entries,
      complete: retained == count
    }
  end

  def decode(
        kind,
        <<interval::little-32, specifiers::little-16, blocks::little-32, data::binary>>
      )
      when kind in [:index, :media_object_index, :timecode_index] do
    base = %{
      interval: interval,
      declared_specifier_count: specifiers,
      declared_block_count: blocks,
      interval_unit: interval_unit(kind)
    }

    with true <- specifiers in 1..32,
         {:ok, specs, rest} <- take(data, specifiers * 4) do
      {entries, complete} = blocks(rest, kind, specifiers, blocks, 64, [], true)
      Map.merge(base, %{specifiers: specifiers(specs), blocks: entries, complete: complete})
    else
      _ -> Map.put(base, :complete, false)
    end
  end

  def decode(kind, <<interval::little-32, specifiers::little-16, data::binary>>)
      when kind in [:index_parameters, :media_object_index_parameters, :timecode_index_parameters] do
    count = min(min(specifiers, div(byte_size(data), 4)), 32)

    %{
      interval: interval,
      interval_unit: interval_unit(kind),
      declared_specifier_count: specifiers,
      specifiers: specifiers(binary_part(data, 0, count * 4)),
      complete: count == specifiers
    }
  end

  def decode(_, _), do: nil

  defp blocks(_, _, _, 0, _, acc, complete), do: {Enum.reverse(acc), complete}
  defp blocks(_, _, _, _, 0, acc, _), do: {Enum.reverse(acc), false}

  defp blocks(data, kind, specs, remaining, limit, acc, complete) do
    case block(data, kind, specs) do
      {:ok, value, tail} ->
        blocks(
          tail,
          kind,
          specs,
          remaining - 1,
          limit - 1,
          [value | acc],
          complete and value.complete
        )

      :error ->
        {Enum.reverse(acc), false}
    end
  end

  defp block(<<count::little-32, range::little-16, data::binary>>, :timecode_index, specs),
    do: block_body(data, specs, count, range)

  defp block(<<count::little-32, data::binary>>, kind, specs) when kind != :timecode_index,
    do: block_body(data, specs, count, nil)

  defp block(_, _, _), do: :error

  defp block_body(data, specs, count, range) do
    width = specs * 4 + if(is_integer(range), do: 4, else: 0)

    with {:ok, positions, rest} <- take(data, specs * 8),
         {:ok, entries, tail} <- take(rest, count * width) do
      retained = min(count, 32)

      records =
        for <<entry::binary-size(^width) <- binary_part(entries, 0, retained * width)>>,
          do: entry(entry, range)

      {:ok,
       %{
         declared_count: count,
         block_positions: for(<<position::little-64 <- positions>>, do: position),
         timecode_range: range,
         records: records,
         complete: retained == count
       }, tail}
    else
      _ -> :error
    end
  end

  defp entry(<<timecode::little-32, data::binary>>, range) when is_integer(range),
    do: %{timecode: timecode, offsets: offsets(data)}

  defp entry(data, _), do: %{offsets: offsets(data)}

  defp offsets(data),
    do: for(<<value::little-32 <- data>>, do: if(value != 0xFFFFFFFF, do: value))

  defp specifiers(data),
    do:
      for(<<stream::little-16, type::little-16 <- data>>,
        do: %{stream_number: stream, type: type}
      )

  defp interval_unit(kind) when kind in [:index, :index_parameters], do: :milliseconds

  defp interval_unit(kind) when kind in [:media_object_index, :media_object_index_parameters],
    do: :media_objects

  defp interval_unit(_), do: :reserved
end
