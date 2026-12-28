defmodule FormatParser.Video.AVIIndexes do
  @moduledoc """
  AVI legacy idx1 and OpenDML super/standard/field indexes. Offsets remain
  declarations; they are never followed into sample data.
  """
  import Bitwise

  @doc "Reads bounded index entries and reports declared, available and retained counts."
  @spec parse([map()]) :: [map()]
  def parse(chunks) do
    {values, _} =
      chunks
      |> Enum.filter(&index?/1)
      |> Enum.take(4096)
      |> Enum.map_reduce(16_384, fn chunk, left ->
        value = decode(chunk, min(left, 256))

        {Map.merge(Map.take(chunk, [:id, :offset, :size, :complete]), value),
         left - length(Map.get(value, :entries, []))}
      end)

    values
  end

  defp index?(%{id: <<"ix", _::16>>}), do: true
  defp index?(%{id: <<a, b, "ix">>}) when a in ?0..?9 and b in ?0..?9, do: true
  defp index?(%{id: id}), do: id in ["idx1", "indx"]

  defp decode(%{id: "idx1", payload: data, complete: complete}, limit) do
    count = div(byte_size(data), 16)
    records = min(count, limit)

    entries =
      for <<id::binary-size(4), flags::little-32, offset::little-32,
            size::little-32 <-
              binary_part(data, 0, records * 16)>> do
        %{
          chunk_id: :binary.copy(id),
          flags: flags,
          keyframe: (flags &&& 0x10) != 0,
          list: (flags &&& 1) != 0,
          no_time: (flags &&& 0x100) != 0,
          offset: offset,
          size: size
        }
      end

    %{
      kind: :legacy,
      available_count: count,
      declared_count: nil,
      entries: entries,
      entries_complete: complete and rem(byte_size(data), 16) == 0 and records == count
    }
  end

  defp decode(
         %{
           payload:
             <<longs::little-16, subtype, type, count::little-32, chunk_id::binary-size(4),
               header::binary-size(12), data::binary>>,
           complete: complete
         },
         limit
       ) do
    base = %{
      index_type: type,
      index_subtype: subtype,
      longs_per_entry: longs,
      chunk_id: :binary.copy(chunk_id),
      declared_count: count
    }

    value =
      if type == 0x80 and subtype == 0 do
        data_index(chunk_id, longs, data, count, limit, complete)
      else
        table(type, subtype, longs, header, data, count, limit, complete)
      end

    Map.merge(base, value)
  end

  defp decode(_, _), do: %{kind: :invalid, entries: [], entries_complete: false}

  defp table(0, subtype, 4, <<_::96>>, data, count, limit, complete) when subtype in [0, 1] do
    records = counts(data, 16, count, limit, complete)

    entries =
      for <<offset::little-64, size::little-32, duration::little-32 <- records.bytes>>,
        do: %{offset: offset, size: size, duration: duration}

    Map.merge(Map.delete(records, :bytes), %{kind: :super, entries: entries})
  end

  defp table(1, subtype, longs, <<base::little-64, _::32>>, data, count, limit, complete)
       when {subtype, longs} in [{0, 2}, {1, 3}] do
    records = counts(data, longs * 4, count, limit, complete)
    entries = for <<entry::binary-size(longs * 4) <- records.bytes>>, do: standard(entry)

    Map.merge(Map.delete(records, :bytes), %{
      kind: if(subtype == 1, do: :field, else: :standard),
      base_offset: base,
      entries: entries
    })
  end

  defp table(_, _, _, _, _, _, _, _),
    do: %{kind: :unsupported, entries: [], entries_complete: false}

  defp counts(data, width, count, limit, complete) do
    available = min(count, div(byte_size(data), width))
    retained = min(available, limit)

    %{
      available_count: available,
      bytes: binary_part(data, 0, retained * width),
      entries_complete: complete and retained == count
    }
  end

  defp data_index("tcdl", longs, data, count, limit, complete) when longs >= 4 do
    width = longs * 4
    records = counts(data, width, count, limit, complete)
    entries = for <<entry::binary-size(^width) <- records.bytes>>, do: discontinuity(entry)
    Map.merge(Map.delete(records, :bytes), %{kind: :timecode_discontinuities, entries: entries})
  end

  defp data_index("time", longs, data, count, limit, complete) when longs >= 3 do
    width = longs * 4
    records = counts(data, width, count, limit, complete)
    entries = for <<entry::binary-size(^width) <- records.bytes>>, do: timecode_sample(entry)
    Map.merge(Map.delete(records, :bytes), %{kind: :timecode_stream, entries: entries})
  end

  defp data_index(
         "film",
         _,
         <<kind::little-32, size::little-32, _::binary>> = data,
         _,
         _,
         complete
       )
       when size >= 24 and size <= byte_size(data) do
    log = binary_part(data, size, byte_size(data) - size)

    %{
      kind: :film_transfer_log,
      log_type: kind,
      header_size: size,
      raw: prefix(log),
      entries: [],
      entries_complete: complete and byte_size(log) <= 4096
    }
  end

  defp data_index(_, _, data, _, _, _),
    do: %{kind: :opaque_index_data, raw: prefix(data), entries: [], entries_complete: false}

  defp discontinuity(<<tick::little-64, timecode::binary-size(8), rest::binary>>) do
    %{tick: tick, timecode: timecode(timecode)}
    |> Map.merge(timecode_extra(rest))
  end

  defp timecode_sample(<<timecode::binary-size(8), rest::binary>>) do
    %{timecode: timecode(timecode)} |> Map.merge(timecode_extra(rest))
  end

  defp timecode(<<rate::little-16, fraction::little-16, frame::little-signed-32>>),
    do: %{rate_code: rate, fractional_frame: fraction / 65_536, frame: frame}

  defp timecode_extra(<<user::little-32, flags::little-32, reel::binary>>) do
    %{
      user_data: user,
      flags: flags,
      color_frame: flags &&& 0xF,
      color_sequence: flags >>> 4 &&& 0xF,
      film_frame: flags >>> 8 &&& 0x1F,
      film_sequence_type: flags >>> 13 &&& 7,
      reel_id_raw: prefix(reel)
    }
  end

  defp timecode_extra(<<user::little-32, rest::binary>>),
    do: %{user_data: user, raw: prefix(rest)}

  defp timecode_extra(rest), do: %{raw: prefix(rest)}

  defp prefix(data),
    do: %{
      size: byte_size(data),
      prefix: :binary.copy(binary_part(data, 0, min(4096, byte_size(data))))
    }

  defp standard(<<offset::little-32, size::little-32, rest::binary>>) do
    %{
      offset: offset,
      size: size &&& 0x7FFFFFFF,
      keyframe: (size &&& 0x80000000) == 0,
      second_field_offset:
        case rest do
          <<field::little-32>> -> field
          _ -> nil
        end
    }
  end
end
