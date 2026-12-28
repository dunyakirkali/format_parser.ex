defmodule FormatParser.Audio.M4AFragments do
  @moduledoc """
  Fragmented MP4 track defaults, decode timestamps and bounded sample-run metadata.
  """
  import Bitwise
  alias FormatParser.Audio.M4ABoxes, as: Boxes

  @directory_limit 4096
  @sample_limit 1_000_000

  @doc "Reads movie fragment defaults and per-track runs; never reads media samples."
  @spec parse([map()]) :: map()
  def parse(boxes) do
    defaults =
      boxes |> Boxes.descendants("trex") |> Enum.flat_map(&trex/1) |> Map.new(&{&1.track_id, &1})

    fragments = boxes |> Enum.filter(&(&1.type == "moof")) |> Enum.map(&fragment(&1, defaults))
    %{defaults: defaults, fragments: fragments}
  end

  defp trex(%{
         data: <<_::32, id::32, description::32, duration::32, size::32, flags::32, _::binary>>
       }) do
    [
      %{
        track_id: id,
        default_sample_description_index: description,
        default_sample_duration: positive(duration),
        default_sample_size: positive(size),
        default_sample_flags: flags
      }
    ]
  end

  defp trex(_), do: []

  defp positive(0), do: nil
  defp positive(n), do: n

  defp fragment(box, defaults) do
    sequence =
      case Boxes.data(Boxes.child(box, "mfhd")) do
        <<_::32, number::32, _::binary>> -> number
        _ -> nil
      end

    %{
      offset: box.offset,
      sequence_number: sequence,
      tracks: box |> Boxes.children("traf") |> Enum.map(&track(&1, defaults))
    }
  end

  defp track(box, defaults) do
    header = tfhd(Boxes.child(box, "tfhd"), defaults)
    timestamp = tfdt(Boxes.child(box, "tfdt"))
    runs = box |> Boxes.children("trun") |> Enum.map(&trun(&1, header || %{}))

    %{
      offset: box.offset,
      header: header,
      track_id: header[:track_id],
      base_decode_time: timestamp,
      runs: runs,
      complete: header != nil and Enum.all?(runs, & &1.complete),
      sample_count: sum(runs, :sample_count),
      duration: sum(runs, :duration),
      media_bytes: sum(runs, :media_bytes)
    }
  end

  defp tfhd(%{data: <<version, flags::24, id::32, rest::binary>>}, defaults) do
    fields = [
      {1, :base_data_offset, 64},
      {2, :sample_description_index, 32},
      {8, :default_sample_duration, 32},
      {16, :default_sample_size, 32},
      {32, :default_sample_flags, 32}
    ]

    case fields(rest, flags, fields, %{}) do
      {values, _} ->
        Map.merge(defaults[id] || %{}, values)
        |> Map.merge(%{
          version: version,
          flags: flags,
          track_id: id,
          duration_is_empty: bit?(flags, 0x010000),
          default_base_is_moof: bit?(flags, 0x020000)
        })

      _ ->
        nil
    end
  end

  defp tfhd(_, _), do: nil

  defp tfdt(%{data: <<0, _::24, n::32, _::binary>>}), do: n
  defp tfdt(%{data: <<1, _::24, n::64, _::binary>>}), do: n
  defp tfdt(_), do: nil

  defp trun(%{data: <<version, flags::24, count::32, rest::binary>>}, defaults)
       when version in [0, 1] do
    case fields(rest, flags, [{1, :data_offset, 32}, {4, :first_sample_flags, 32}], %{}) do
      {values, rest} ->
        sample_fields = [
          {0x100, :duration, 32},
          {0x200, :size, 32},
          {0x400, :flags, 32},
          {0x800, :composition_offset, 32}
        ]

        result = sample_values(rest, count, flags, sample_fields, defaults, version)

        values =
          if values[:data_offset], do: Map.update!(values, :data_offset, &signed/1), else: values

        Map.merge(
          result,
          Map.merge(values, %{version: version, flags: flags, declared_count: count})
        )

      _ ->
        incomplete(count)
    end
  end

  defp trun(_, _), do: incomplete(nil)

  defp incomplete(count),
    do: %{
      declared_count: count,
      complete: false,
      sample_count: nil,
      duration: nil,
      media_bytes: nil,
      entries: []
    }

  defp sample_values(rest, count, flags, sample_fields, defaults, version) do
    field_count = Enum.count(sample_fields, fn {mask, _, _} -> bit?(flags, mask) end)

    if field_count == 0 do
      %{
        complete: true,
        sample_count: count,
        duration: multiply(count, defaults[:default_sample_duration]),
        media_bytes: multiply(count, defaults[:default_sample_size]),
        entries: [],
        directory_truncated: count > 0
      }
    else
      n = min(count, min(@sample_limit, div(byte_size(rest), 4 * field_count)))

      {duration, bytes, entries} =
        walk(rest, n, flags, sample_fields, defaults, version, {0, 0, []}, 0)

      %{
        complete: count == n,
        sample_count: if(count == n, do: count),
        duration: if(count == n, do: duration),
        media_bytes: if(count == n, do: bytes),
        entries: Enum.reverse(entries),
        directory_truncated: count > @directory_limit
      }
    end
  end

  defp walk(_, 0, _, _, _, _, totals, _), do: totals

  defp walk(rest, n, flags, fields, defaults, version, {duration, bytes, entries}, index) do
    {sample, rest} = fields(rest, flags, fields, %{})

    sample =
      sample
      |> Map.put_new(:duration, defaults[:default_sample_duration])
      |> Map.put_new(:size, defaults[:default_sample_size])
      |> Map.put_new(:flags, defaults[:default_sample_flags])

    sample =
      if version == 1 and is_integer(sample[:composition_offset]),
        do: Map.update!(sample, :composition_offset, &signed/1),
        else: sample

    entries = if index < @directory_limit, do: [sample | entries], else: entries

    walk(
      rest,
      n - 1,
      flags,
      fields,
      defaults,
      version,
      {plus(duration, sample.duration), plus(bytes, sample.size), entries},
      index + 1
    )
  end

  defp fields(rest, _, [], acc), do: {acc, rest}

  defp fields(rest, flags, [{mask, key, width} | fields], acc) do
    if bit?(flags, mask) do
      case rest do
        <<value::size(width), next::binary>> ->
          fields(next, flags, fields, Map.put(acc, key, value))

        _ ->
          nil
      end
    else
      fields(rest, flags, fields, acc)
    end
  end

  defp bit?(flags, bit), do: band(flags, bit) != 0
  defp signed(value) when value >= 0x80000000, do: value - 0x100000000
  defp signed(value), do: value
  defp multiply(a, b) when is_integer(a) and is_integer(b), do: a * b
  defp multiply(_, _), do: nil
  defp plus(a, b) when is_integer(a) and is_integer(b), do: a + b
  defp plus(_, _), do: nil
  defp sum(entries, key), do: Enum.reduce(entries, 0, &plus(&1[key], &2))

  @doc "Summarizes the observed fragments for a track; unknown durations remain nil."
  @spec summary(map(), integer() | nil) :: map() | nil
  def summary(_, nil), do: nil

  def summary(info, id) do
    tracks = info.fragments |> Enum.flat_map(& &1.tracks) |> Enum.filter(&(&1.track_id == id))

    case tracks do
      [] ->
        nil

      _ ->
        complete = Enum.all?(tracks, & &1.complete)

        %{
          complete: complete,
          fragment_count: length(tracks),
          sample_count: if(complete, do: sum(tracks, :sample_count)),
          media_bytes: if(complete, do: sum(tracks, :media_bytes)),
          sample_duration: if(complete, do: sum(tracks, :duration)),
          decode_duration: if(complete, do: timeline(tracks))
        }
    end
  end

  defp timeline(tracks) do
    Enum.reduce_while(tracks, 0, fn track, cursor ->
      start = track.base_decode_time || cursor

      if is_integer(track.duration),
        do: {:cont, max(cursor, start + track.duration)},
        else: {:halt, nil}
    end)
  end
end
