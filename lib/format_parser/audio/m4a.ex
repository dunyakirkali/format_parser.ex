defmodule FormatParser.Audio.M4A do
  @moduledoc """
  Dependency-free audio ISO BMFF metadata: brands, movies, tracks, sample tables,
  decoder configurations, edit lists and iTunes/QuickTime metadata.
  """

  alias FormatParser.Audio
  alias FormatParser.Audio.{M4ABoxes, M4ACodec, M4AFragments, M4AHeaders, M4ASamples, M4ATags}
  alias M4ABoxes, as: Boxes

  @audio_brands ["M4A ", "M4B ", "M4P ", "M4R ", "F4A ", "F4B "]
  @generic_brands ~w(isom iso2 iso3 iso4 iso5 iso6 iso7 iso8 iso9 mp41 mp42 dash)
  @ignored_brands ~w(heic heix heim heis hevc hevx hevm hevs avif avis mif1 msf1 miaf)

  @doc "Reads a recognized M4A-family file or a generic audio-only ISO BMFF movie."
  @spec parse(binary()) :: Audio.t() | {:error, binary()}
  def parse(<<_::32, "ftyp", _::binary>> = file) do
    {boxes, warnings} = Boxes.parse(file)
    brands = brands(List.first(boxes))
    movie = Enum.find(boxes, &(&1.type == "moov"))
    movie_header = M4AHeaders.timing(Boxes.child(movie, "mvhd"))

    track_boxes = Boxes.children(movie, "trak")
    tracks = track_boxes |> Enum.take(128) |> Enum.map(&track(&1, movie_header))
    warnings = if length(track_boxes) > 128, do: warnings ++ [:track_count_limit], else: warnings

    if recognized?(brands, tracks, warnings),
      do: result(brands, boxes, movie_header, tracks, warnings),
      else: {:error, file}
  end

  def parse(file), do: {:error, file}

  defp brands(%{type: "ftyp", data: <<major::binary-size(4), minor::32, rest::binary>>})
       when rem(byte_size(rest), 4) == 0 and byte_size(rest) <= 65_536 do
    %{
      major_brand: :binary.copy(major),
      minor_version: minor,
      compatible_brands: for(<<brand::binary-size(4) <- rest>>, do: :binary.copy(brand))
    }
  end

  defp brands(_), do: nil

  defp recognized?(nil, _, _), do: false

  defp recognized?(%{major_brand: major, compatible_brands: brands}, tracks, warnings) do
    all = [major | brands]

    cond do
      Enum.any?(all, &(&1 in @ignored_brands)) -> false
      Enum.any?(tracks, &visual_track?/1) -> false
      Enum.any?(all, &(&1 in @audio_brands)) -> true
      major in @generic_brands and warnings == [] -> audio_only?(tracks)
      true -> false
    end
  end

  defp audio_only?(tracks) do
    Enum.any?(tracks, &audio_track?/1) and not Enum.any?(tracks, &visual_track?/1)
  end

  defp audio_track?(%{handler: %{type: "soun"}}), do: true
  defp audio_track?(_), do: false
  defp visual_track?(%{handler: %{type: type}}) when type in ["vide", "pict"], do: true
  defp visual_track?(_), do: false

  defp result(brands, boxes, movie, tracks, warnings) do
    fragments = M4AFragments.parse(boxes)
    tracks = Enum.map(tracks, &with_fragments(&1, fragments, warnings))
    audio_tracks = Enum.filter(tracks, &audio_track?/1)
    primary = Enum.find(audio_tracks, &enabled?/1) || List.first(audio_tracks) || %{}
    first = List.first(primary[:sample_descriptions] || []) || %{}
    metadata = M4ATags.parse(boxes)

    %Audio{
      format: :m4a,
      sample_rate_hz: first[:effective_sample_rate_hz],
      num_audio_channels: first[:effective_channels],
      intrinsics:
        Map.merge(brands, %{
          movie_header: movie,
          tracks: tracks,
          primary_track_id: primary[:track_header][:track_id],
          codec: first[:codec],
          bits_per_sample: first[:effective_bits_per_sample],
          duration_seconds: primary[:duration_seconds] || movie[:duration_seconds],
          media_duration_seconds: primary[:media_duration_seconds],
          sample_count: primary[:sample_count],
          average_bitrate_bps: primary[:average_bitrate_bps],
          metadata: metadata,
          tags: metadata.tags,
          boxes: Boxes.inventory(boxes),
          warnings: warnings ++ if(is_nil(movie), do: [:missing_movie_header], else: []),
          fragmented: Enum.any?(boxes, &(&1.type == "moof")),
          fragments: fragments
        })
    }
  end

  defp with_fragments(track, fragments, warnings) do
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

  defp enabled?(%{track_header: %{enabled: enabled}}), do: enabled
  defp enabled?(_), do: false

  defp track(box, movie) do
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

    descriptions =
      if handler && handler.type == "soun",
        do: M4ACodec.descriptions(Boxes.child(stbl, "stsd")),
        else: []

    sample_count =
      if table.sample_sizes[:complete],
        do: table.sample_sizes[:declared_count],
        else: table.timing[:sample_count]

    %{
      track_header: track,
      handler: handler,
      media_header: header,
      sound_header: M4AHeaders.sound(Boxes.child(info, "smhd")),
      references: M4AHeaders.references(Boxes.child(box, "tref")),
      edit_list: edits,
      sample_table: table,
      sample_descriptions: descriptions,
      sample_count: sample_count,
      duration_seconds: duration,
      media_duration_seconds: media_duration,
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
end
