defmodule FormatParser.Video.BMFF do
  @moduledoc """
  ISO BMFF/QuickTime MP4 and MOV video metadata built on the bounded M4A box,
  track, sample table, fragment and metadata readers.
  """
  alias FormatParser.Audio.{M4ABoxes, M4ACodec, M4AFragments, M4AHeaders, M4ATags}
  alias FormatParser.Metadata.BMFFTracks, as: Tracks
  alias FormatParser.Video
  alias FormatParser.Video.BMFFCodec
  alias M4ABoxes, as: Boxes

  @generic ~w(isom iso2 iso3 iso4 iso5 iso6 iso7 iso8 iso9 mp41 mp42 dash avc1 MSNV) ++ ["M4V "]
  @image_brands ~w(heic heix heim heis hevc hevx hevm hevs avif avis mif1 msf1 miaf j2is jpgs)
  @audio_brands ["M4A ", "M4B ", "M4P ", "M4R ", "F4A ", "F4B "]

  @doc "Reads a recognized MP4/MOV file, rejecting image and audio-only generic movies."
  @spec parse(binary()) :: Video.t() | {:error, binary()}
  def parse(file) do
    {boxes, warnings} = Boxes.parse(file)
    brands = Boxes.brands(Boxes.child(%{children: boxes}, "ftyp"))
    movie = Boxes.child(%{children: boxes}, "moov")
    header = M4AHeaders.timing(Boxes.child(movie, "mvhd"))
    track_boxes = Boxes.children(movie, "trak")

    tracks =
      track_boxes
      |> Enum.take(128)
      |> Enum.map(fn box -> Tracks.track(box, header, &describe/2) end)

    warnings = if length(track_boxes) > 128, do: warnings ++ [:track_count_limit], else: warnings

    case format(brands, tracks, header, file) do
      nil -> {:error, file}
      format -> result(format, brands, header, tracks, boxes, warnings)
    end
  end

  defp describe(%{type: "soun"}, box), do: M4ACodec.descriptions(box)
  defp describe(%{type: type}, box) when type in ["vide", "pict"], do: BMFFCodec.descriptions(box)
  defp describe(_, nil), do: []

  defp describe(_, box),
    do:
      box.children
      |> Enum.take(32)
      |> Enum.map(&%{codec: &1.type, offset: &1.offset, raw: Boxes.raw(&1.data)})

  defp format(%{major_brand: major, compatible_brands: compatible}, tracks, _, _) do
    all = [major | compatible]

    cond do
      Enum.any?(all, &(&1 in @image_brands)) -> nil
      major == "qt  " -> :mov
      major in ["mp41", "mp42", "M4V "] -> :mp4
      Enum.any?(all, &(&1 in @audio_brands)) and not Enum.any?(tracks, &video?/1) -> nil
      Enum.any?(tracks, &video?/1) and Enum.any?(all, &(&1 in @generic)) -> :mp4
      true -> nil
    end
  end

  defp format(nil, tracks, header, file) do
    case file do
      <<_::32, "ftypmp4", _::binary>> ->
        :mp4

      <<_::32, "ftypqt", _::binary>> ->
        :mov

      <<_::32, type::binary-size(4), _::binary>>
      when type in ["moov", "mdat", "wide", "free", "skip"] ->
        if header && Enum.any?(tracks, &video?/1), do: :mov

      _ ->
        nil
    end
  end

  defp video?(%{handler: %{type: type}}) when type in ["vide", "pict"], do: true
  defp video?(_), do: false
  defp audio?(%{handler: %{type: "soun"}}), do: true
  defp audio?(_), do: false

  defp result(format, brands, header, tracks, boxes, warnings) do
    fragments = M4AFragments.parse(boxes)

    tracks =
      tracks
      |> Enum.map(&Tracks.with_fragments(&1, fragments, warnings))
      |> Enum.map(&video_details/1)

    video_tracks = Enum.filter(tracks, &video?/1)
    audio_tracks = Enum.filter(tracks, &audio?/1)
    primary = Enum.find(video_tracks, &Tracks.enabled?/1) || List.first(video_tracks) || %{}
    sample = List.first(primary[:sample_descriptions] || []) || %{}
    metadata = M4ATags.parse(boxes)

    intrinsics =
      Map.merge(brands || %{}, %{
        movie_header: header,
        tracks: tracks,
        primary_video_track_id: primary[:track_header][:track_id],
        video_track_count: length(video_tracks),
        audio_track_count: length(audio_tracks),
        codec: sample[:codec],
        duration_seconds: presentation_duration(header, tracks, warnings),
        media_duration_seconds: primary[:media_duration_seconds],
        average_frame_rate_fps: primary[:average_frame_rate_fps],
        sample_count: primary[:sample_count],
        average_bitrate_bps: primary[:average_bitrate_bps],
        rotation_clockwise_degrees: primary[:rotation_clockwise_degrees],
        display_width_px: primary[:display_width_px],
        display_height_px: primary[:display_height_px],
        metadata: metadata,
        tags: metadata.tags,
        boxes: Boxes.inventory(boxes),
        fragmented: Enum.any?(boxes, &(&1.type == "moof")),
        fragments: fragments,
        warnings: warnings ++ if(is_nil(header), do: [:missing_movie_header], else: [])
      })

    %Video{
      format: format,
      width_px: primary[:width_px],
      height_px: primary[:height_px],
      intrinsics: intrinsics
    }
  end

  defp video_details(track) do
    if video?(track),
      do: Map.merge(track, geometry(track)) |> Map.merge(frame_rates(track)),
      else: track
  end

  defp geometry(track) do
    header = track.track_header || %{}
    sample = List.first(track.sample_descriptions) || %{}
    width = sample[:width_px] || integer_dimension(header[:width])
    height = sample[:height_px] || integer_dimension(header[:height])
    angle = rotation(header[:matrix])
    display_w = positive_dimension(header[:width]) || width
    display_h = positive_dimension(header[:height]) || height

    {display_w, display_h} =
      if angle in [90, 270], do: {display_h, display_w}, else: {display_w, display_h}

    %{
      width_px: width,
      height_px: height,
      rotation_clockwise_degrees: angle,
      display_width_px: display_w,
      display_height_px: display_h
    }
  end

  defp integer_dimension(n) when is_number(n) and n > 0, do: if(n == trunc(n), do: trunc(n))
  defp integer_dimension(_), do: nil
  defp positive_dimension(n) when is_number(n) and n > 0, do: integer_dimension(n) || n
  defp positive_dimension(_), do: nil

  # Only exact cardinal unit rotations with no projective component are labeled.
  defp rotation([65_536, 0, 0, 0, 65_536, 0, _, _, 1_073_741_824]), do: 0
  defp rotation([0, 65_536, 0, -65_536, 0, 0, _, _, 1_073_741_824]), do: 90
  defp rotation([-65_536, 0, 0, 0, -65_536, 0, _, _, 1_073_741_824]), do: 180
  defp rotation([0, -65_536, 0, 65_536, 0, 0, _, _, 1_073_741_824]), do: 270
  defp rotation(_), do: nil

  defp frame_rates(track) do
    sample = List.first(track.sample_descriptions) || %{}
    duration = track.sample_duration_seconds
    rate = frame_rate(track.sample_count, duration, sample[:frame_count])

    %{
      average_frame_rate_fps: rate,
      variable_sample_duration:
        variable_duration(track.sample_table.timing, track[:fragment_summary])
    }
  end

  defp frame_rate(count, duration, 1)
       when is_number(duration) and duration > 0 and is_integer(count), do: count / duration

  defp frame_rate(_, _, _), do: nil

  defp variable_duration(%{complete: true, entries: [_ | _] = entries}, nil),
    do: entries |> Enum.map(& &1.sample_delta) |> Enum.uniq() |> length() > 1

  defp variable_duration(_, _), do: nil

  defp presentation_duration(%{duration_seconds: duration}, _, _)
       when is_number(duration) and duration > 0, do: duration

  defp presentation_duration(_, tracks, []) do
    durations =
      tracks |> Enum.filter(&(video?(&1) or audio?(&1))) |> Enum.map(& &1.duration_seconds)

    if durations != [] and Enum.all?(durations, &is_number/1), do: Enum.max(durations)
  end

  defp presentation_duration(_, _, _), do: nil
end
