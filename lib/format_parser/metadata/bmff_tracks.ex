defmodule FormatParser.Metadata.BMFFTracks do
  @moduledoc "Shared ISO BMFF track timing, sample tables and fragment aggregation."
  alias FormatParser.Audio.{M4ABoxes, M4AFragments, M4AHeaders, M4ASamples}
  alias M4ABoxes, as: Boxes

  @doc "Adds observed fragment metadata and complete aggregate statistics to a track."
  @spec with_fragments(map(), map(), [term()]) :: map()
  def with_fragments(track, fragments, warnings) do
    case M4AFragments.summary(fragments, track.track_header[:track_id]) do
      nil -> track
      summary -> fragment_track(track, summary, warnings)
    end
  end

  defp fragment_track(track, summary, warnings) do
    table = track.sample_table
    scale = track.media_header[:timescale]
    complete = summary.complete and warnings == []
    initial_ticks = table.timing[:duration]
    initial_bytes = table.sample_sizes[:total_bytes]
    ticks = total(initial_ticks, summary.sample_duration)
    observed_seconds = M4AHeaders.seconds(max_known(summary.decode_duration, ticks), scale)
    counted_seconds = M4AHeaders.seconds(ticks, scale)

    media_duration =
      positive_or(track.media_header[:duration_seconds], if(complete, do: observed_seconds))

    seconds =
      if track.edit_list[:duration_seconds],
        do: track.edit_list.duration_seconds,
        else: max_seconds(track.duration_seconds, media_duration)

    Map.merge(track, %{
      fragment_summary: summary,
      sample_duration_seconds: if(complete, do: counted_seconds),
      duration_seconds: seconds,
      media_duration_seconds: media_duration,
      sample_count: if(complete, do: total(track.sample_count, summary.sample_count)),
      average_bitrate_bps:
        if(complete, do: average(total(initial_bytes, summary.media_bytes), counted_seconds))
    })
  end

  defp max_seconds(a, b) when is_number(a) and is_number(b), do: max(a, b)
  defp max_seconds(a, b), do: positive_or(a, b)

  defp positive_or(n, _) when is_number(n) and n > 0, do: n
  defp positive_or(_, fallback), do: fallback
  defp total(a, b) when is_integer(a) and is_integer(b), do: a + b
  defp total(_, _), do: nil
  defp max_known(a, b) when is_integer(a) and is_integer(b), do: max(a, b)
  defp max_known(a, _) when is_integer(a), do: a
  defp max_known(_, b), do: b

  @doc "Whether the track header marks this track enabled."
  @spec enabled?(map()) :: boolean()
  def enabled?(%{track_header: %{enabled: enabled}}), do: enabled
  def enabled?(_), do: false

  @doc "Reads common timing, references, sample tables and handler-specific sample descriptions."
  @spec track(map(), map() | nil, (map() | nil, map() | nil -> [map()])) :: map()
  def track(box, movie, describe) do
    track = M4AHeaders.track(Boxes.child(box, "tkhd"))
    media = Boxes.child(box, "mdia")
    header = M4AHeaders.timing(Boxes.child(media, "mdhd"))
    handler = M4AHeaders.handler(Boxes.child(media, "hdlr"))
    info = Boxes.child(media, "minf")
    stbl = Boxes.child(info, "stbl")
    table = M4ASamples.parse(stbl)

    edits =
      box |> Boxes.child("edts") |> Boxes.child("elst") |> M4AHeaders.edits(movie[:timescale])

    duration =
      edits[:duration_seconds] || M4AHeaders.seconds(track[:duration], movie[:timescale]) ||
        header[:duration_seconds]

    media_duration =
      positive_or(
        header[:duration_seconds],
        M4AHeaders.seconds(table.timing[:duration], header[:timescale])
      )

    descriptions = describe.(handler, Boxes.child(stbl, "stsd"))

    sample_count =
      if table.sample_sizes[:complete],
        do: table.sample_sizes[:declared_count],
        else: table.timing[:sample_count]

    %{
      track_header: track,
      handler: handler,
      media_header: header,
      sound_header: M4AHeaders.sound(Boxes.child(info, "smhd")),
      video_header: video_header(Boxes.child(info, "vmhd")),
      references: M4AHeaders.references(Boxes.child(box, "tref")),
      edit_list: edits,
      sample_table: table,
      sample_descriptions: descriptions,
      sample_count: sample_count,
      duration_seconds: duration,
      media_duration_seconds: media_duration,
      sample_duration_seconds: M4AHeaders.seconds(table.timing[:duration], header[:timescale]),
      average_bitrate_bps: average(table.sample_sizes[:total_bytes], media_duration),
      data_references: info |> Boxes.child("dinf") |> Boxes.child("dref") |> data_references()
    }
  end

  defp average(bytes, seconds) when is_integer(bytes) and is_number(seconds) and seconds > 0,
    do: bytes * 8 / seconds

  defp average(_, _), do: nil

  defp data_references(nil), do: []

  defp data_references(box) do
    Enum.map(box.children, fn entry ->
      %{type: entry.type, value: Boxes.raw(entry.data)}
    end)
  end

  defp video_header(%{
         data: <<version, flags::24, graphics_mode::16, r::16, g::16, b::16, _::binary>>
       }),
       do: %{
         version: version,
         flags: flags,
         graphics_mode: graphics_mode,
         operation_color: {r, g, b}
       }

  defp video_header(_), do: nil
end
