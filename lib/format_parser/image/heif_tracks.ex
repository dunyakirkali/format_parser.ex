defmodule FormatParser.Image.HEIFTracks do
  @moduledoc false

  alias FormatParser.Image.HEIFBoxes
  alias FormatParser.Image.HEIFProperties

  @doc "Reads image-sequence track headers, timing and sample descriptions."
  @spec parse(map() | nil) :: map()
  def parse(nil), do: %{movie_header: nil, tracks: []}

  def parse(movie) do
    %{
      movie_header: timing(HEIFBoxes.child(movie, "mvhd")),
      tracks: movie |> HEIFBoxes.children("trak") |> Enum.take(32) |> Enum.map(&track/1)
    }
  end

  defp track(box) do
    media = HEIFBoxes.child(box, "mdia")
    info = if media, do: HEIFBoxes.child(media, "minf")
    samples = if info, do: HEIFBoxes.child(info, "stbl")

    %{
      header: track_header(HEIFBoxes.child(box, "tkhd")),
      handler: if(media, do: handler(HEIFBoxes.child(media, "hdlr"))),
      media_header: if(media, do: timing(HEIFBoxes.child(media, "mdhd"))),
      sample_table: sample_table(samples)
    }
  end

  defp handler(%{data: <<_::64, type::binary-size(4), _::binary>>}), do: type
  defp handler(_), do: nil

  defp timing(
         %{
           data:
             <<0, flags::24, created::32, modified::32, scale::32, duration::32, rest::binary>>
         } = box
       ),
       do: timing_result(box.type, flags, created, modified, scale, duration, rest)

  defp timing(
         %{
           data:
             <<1, flags::24, created::64, modified::64, scale::32, duration::64, rest::binary>>
         } = box
       ),
       do: timing_result(box.type, flags, created, modified, scale, duration, rest)

  defp timing(_), do: nil

  defp timing_result(type, flags, created, modified, scale, duration, rest) do
    base = %{
      flags: flags,
      creation_time_raw: created,
      modification_time_raw: modified,
      timescale: scale,
      duration: duration,
      duration_seconds:
        if(scale > 0 and duration not in [0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF], do: {duration, scale})
    }

    case {type, rest} do
      {"mdhd", <<_::1, a::5, b::5, c::5, _::16, _::binary>>} ->
        Map.put(base, :language, <<a + 96, b + 96, c + 96>>)

      _ ->
        base
    end
  end

  defp track_header(%{
         data:
           <<0, flags::24, created::32, modified::32, id::32, _::32, duration::32, rest::binary>>
       }),
       do: track_details(flags, created, modified, id, duration, rest)

  defp track_header(%{
         data:
           <<1, flags::24, created::64, modified::64, id::32, _::32, duration::64, rest::binary>>
       }),
       do: track_details(flags, created, modified, id, duration, rest)

  defp track_header(_), do: nil

  defp track_details(
         flags,
         created,
         modified,
         id,
         duration,
         <<_::64, layer::signed-16, alternate::16, volume::signed-16, _::16,
           matrix::binary-size(36), width::32, height::32, _::binary>>
       ) do
    %{
      flags: flags,
      creation_time_raw: created,
      modification_time_raw: modified,
      track_id: id,
      duration: duration,
      layer: layer,
      alternate_group: alternate,
      volume: {volume, 256},
      matrix: for(<<n::signed-32 <- matrix>>, do: n),
      width: {width, 65_536},
      height: {height, 65_536},
      width_px: if(width > 0 and rem(width, 65_536) == 0, do: div(width, 65_536)),
      height_px: if(height > 0 and rem(height, 65_536) == 0, do: div(height, 65_536))
    }
  end

  defp track_details(_, _, _, _, _, _), do: nil

  defp sample_table(nil), do: %{}

  defp sample_table(box) do
    %{
      sample_count: sample_count(HEIFBoxes.child(box, "stsz"), HEIFBoxes.child(box, "stz2")),
      timing: sample_timing(HEIFBoxes.child(box, "stts")),
      descriptions: descriptions(HEIFBoxes.child(box, "stsd"))
    }
  end

  defp sample_count(%{data: <<_::32, size::32, count::32, _::binary>>}, _),
    do: %{sample_size: size, count: count}

  defp sample_count(_, %{data: <<_::32, _::24, size, count::32, _::binary>>}),
    do: %{field_size: size, count: count}

  defp sample_count(_, _), do: nil

  defp sample_timing(%{data: <<0, _::24, count::32, data::binary>>})
       when count <= 4096 and byte_size(data) == count * 8 do
    entries =
      for <<samples::32, delta::32 <- data>>, do: %{sample_count: samples, sample_delta: delta}

    %{
      entries: entries,
      sample_count: Enum.reduce(entries, 0, &(&1.sample_count + &2)),
      duration: Enum.reduce(entries, 0, &(&1.sample_count * &1.sample_delta + &2))
    }
  end

  defp sample_timing(_), do: nil

  defp descriptions(nil), do: []
  defp descriptions(box), do: box.children |> Enum.take(8) |> Enum.map(&description/1)

  defp description(
         %{
           type: type,
           data:
             <<_::binary-size(6), ref::16, _::binary-size(16), w::16, h::16, horizontal::32,
               vertical::32, _::32, count::16, compressor::binary-size(32), depth::16, _::16,
               _::binary>>
         } = box
       )
       when type in ["av01", "hvc1", "hev1", "avc1", "avc3", "jpeg", "uncv"] do
    %{
      type: type,
      data_reference_index: ref,
      width_px: w,
      height_px: h,
      horizontal_resolution: {horizontal, 65_536},
      vertical_resolution: {vertical, 65_536},
      frame_count: count,
      compressor_name_raw: :binary.copy(compressor),
      depth: depth,
      properties: HEIFProperties.parse(box.children, 65_536)
    }
  end

  defp description(box), do: %{type: box.type, length: box.data_length}
end
