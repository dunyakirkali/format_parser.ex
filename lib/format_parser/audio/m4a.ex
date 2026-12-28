defmodule FormatParser.Audio.M4A do
  @moduledoc """
  Dependency-free audio ISO BMFF metadata: brands, movies, tracks, sample tables,
  decoder configurations, edit lists and iTunes/QuickTime metadata.
  """

  alias FormatParser.Audio
  alias FormatParser.Audio.{M4ABoxes, M4ACodec, M4AFragments, M4AHeaders, M4ATags}
  alias FormatParser.Metadata.BMFFTracks, as: Tracks
  alias M4ABoxes, as: Boxes

  @audio_brands ["M4A ", "M4B ", "M4P ", "M4R ", "F4A ", "F4B "]
  @generic_brands ~w(isom iso2 iso3 iso4 iso5 iso6 iso7 iso8 iso9 mp41 mp42 dash)
  @ignored_brands ~w(heic heix heim heis hevc hevx hevm hevs avif avis mif1 msf1 miaf)

  @doc "Reads a recognized M4A-family file or a generic audio-only ISO BMFF movie."
  @spec parse(binary()) :: Audio.t() | {:error, binary()}
  def parse(<<_::32, "ftyp", _::binary>> = file) do
    {boxes, warnings} = Boxes.parse(file)
    brands = Boxes.brands(List.first(boxes))
    movie = Enum.find(boxes, &(&1.type == "moov"))
    movie_header = M4AHeaders.timing(Boxes.child(movie, "mvhd"))

    track_boxes = Boxes.children(movie, "trak")

    tracks =
      track_boxes
      |> Enum.take(128)
      |> Enum.map(fn box -> Tracks.track(box, movie_header, &describe/2) end)

    warnings = if length(track_boxes) > 128, do: warnings ++ [:track_count_limit], else: warnings

    if recognized?(brands, tracks, warnings),
      do: result(brands, boxes, movie_header, tracks, warnings),
      else: {:error, file}
  end

  def parse(file), do: {:error, file}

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
    tracks = Enum.map(tracks, &Tracks.with_fragments(&1, fragments, warnings))
    audio_tracks = Enum.filter(tracks, &audio_track?/1)
    primary = Enum.find(audio_tracks, &Tracks.enabled?/1) || List.first(audio_tracks) || %{}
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

  defp describe(%{type: "soun"}, stsd), do: M4ACodec.descriptions(stsd)
  defp describe(_, _), do: []
end
