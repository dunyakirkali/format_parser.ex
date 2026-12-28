defmodule FormatParser.Video.AVI do
  @moduledoc """
  RIFF AVI and OpenDML stream metadata. No media samples or codec payloads
  are decoded; index offsets are not followed.
  """
  import Bitwise
  alias FormatParser.Audio.WAVFormat
  alias FormatParser.Image.BMPHeader
  alias FormatParser.Video
  alias FormatParser.Video.{AVIChunks, AVIIndexes}

  @doc "Parses a RIFF AVI file, including bounded partial metadata."
  @spec parse(binary()) :: Video.t() | {:error, binary()}
  def parse(<<"RIFF", _::32, "AVI ", _::binary>> = file) do
    %{segments: segments, complete: complete, trailing_bytes: trailing} = AVIChunks.read(file)
    nodes = flatten(segments)
    header = nodes |> first("avih") |> main_header()
    frames = nodes |> first("dmlh") |> extended_header()

    streams =
      nodes |> Enum.filter(&(&1.type == "strl")) |> Enum.with_index() |> Enum.map(&stream/1)

    primary =
      Enum.find(streams, &(&1[:type] == "vids" and not &1[:disabled])) ||
        Enum.find(streams, &(&1[:type] == "vids")) || %{}

    dimensions = primary[:format] || %{}
    width = positive(header[:width_px]) || positive(dimensions[:width])
    height = positive(header[:height_px]) || absolute(dimensions[:signed_height])
    indexes = AVIIndexes.parse(nodes)

    %Video{
      format: :avi,
      width_px: width,
      height_px: height,
      intrinsics: %{
        main_header: header,
        open_dml_total_frames: frames,
        streams: streams,
        primary_video_stream: primary[:number],
        duration_seconds: duration(streams, header, frames, primary),
        recording_datetime: nodes |> first("IDIT") |> text(),
        character_set: nodes |> first("CSET") |> charset(),
        info_tags: info_tags(nodes),
        indexes: indexes,
        open_dml: open_dml?(frames, indexes, segments, nodes),
        segments: Enum.map(segments, &inventory/1),
        complete: complete,
        trailing_bytes: trailing
      }
    }
  end

  def parse(file), do: {:error, file}

  defp open_dml?(frames, indexes, segments, nodes) do
    frames != nil or Enum.any?(indexes, &Map.has_key?(&1, :index_type)) or
      Enum.any?(segments, &(&1.type == "AVIX")) or
      Enum.any?(nodes, &(&1.type == "odml" or &1.id == "vprp"))
  end

  defp flatten(nodes), do: Enum.flat_map(nodes, fn node -> [node | flatten(node.children)] end)

  defp inventory(node) do
    node
    |> Map.delete(:payload)
    |> Map.update!(:children, &Enum.map(&1, fn n -> inventory(n) end))
  end

  defp first(nodes, id), do: Enum.find(nodes, &(&1.id == id))
  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_), do: nil
  defp absolute(n) when is_integer(n) and n != 0, do: abs(n)
  defp absolute(_), do: nil

  defp main_header(%{
         complete: true,
         payload: <<
           micros::little-32,
           max_bytes::little-32,
           padding::little-32,
           flags::little-32,
           total::little-32,
           initial::little-32,
           streams::little-32,
           buffer::little-32,
           width::little-32,
           height::little-32,
           reserved::binary-size(16),
           _::binary
         >>
       }) do
    %{
      microseconds_per_frame: micros,
      max_bytes_per_second: max_bytes,
      padding_granularity: padding,
      flags: flags,
      has_index: flag?(flags, 0x10),
      must_use_index: flag?(flags, 0x20),
      interleaved: flag?(flags, 0x100),
      was_capture_file: flag?(flags, 0x10000),
      copyrighted: flag?(flags, 0x20000),
      total_frames: total,
      initial_frames: initial,
      declared_stream_count: streams,
      suggested_buffer_size: buffer,
      width_px: width,
      height_px: height,
      reserved: :binary.copy(reserved),
      frame_rate: if(micros > 0, do: 1_000_000 / micros)
    }
  end

  defp main_header(_), do: %{}

  defp extended_header(%{complete: true, payload: <<frames::little-32, _::binary>>}), do: frames
  defp extended_header(_), do: nil

  defp stream({node, number}) do
    children = node.children
    base = children |> first("strh") |> stream_header()
    format = stream_format(base[:type], first(children, "strf"))

    base
    |> Map.merge(%{
      number: number,
      offset: node.offset,
      format: format,
      name: children |> first("strn") |> text(),
      codec_data: children |> first("strd") |> raw(),
      video_properties: children |> first("vprp") |> video_properties(),
      format_raw: children |> first("strf") |> raw()
    })
  end

  defp stream_header(%{
         complete: true,
         payload: <<
           type::binary-size(4),
           handler::binary-size(4),
           flags::little-32,
           priority::little-16,
           language::little-16,
           initial::little-32,
           scale::little-32,
           rate::little-32,
           start::little-32,
           length::little-32,
           buffer::little-32,
           quality::little-32,
           sample_size::little-32,
           rect::binary
         >>
       }) do
    %{
      type: :binary.copy(type),
      handler: :binary.copy(handler),
      flags: flags,
      disabled: flag?(flags, 1),
      video_palette_changes: flag?(flags, 0x10000),
      priority: priority,
      language_id: language,
      initial_frames: initial,
      scale: scale,
      rate: rate,
      start: start,
      length: length,
      suggested_buffer_size: buffer,
      quality: if(quality == 0xFFFFFFFF, do: :default, else: quality),
      quality_raw: quality,
      sample_size: sample_size,
      destination_rectangle: rectangle(rect),
      time_base_seconds: ratio(scale, rate, scale),
      samples_per_second: ratio(rate, scale, rate),
      start_seconds: ratio(start * scale, rate, scale),
      duration_seconds: ratio(length * scale, rate, scale)
    }
  end

  defp stream_header(_), do: %{}

  defp rectangle(
         <<left::little-signed-16, top::little-signed-16, right::little-signed-16,
           bottom::little-signed-16, _::binary>>
       ),
       do: %{left: left, top: top, right: right, bottom: bottom}

  defp rectangle(_), do: nil

  defp stream_format("auds", %{complete: true, payload: data}),
    do: WAVFormat.parse(binary_part(data, 0, min(4096, byte_size(data))), :little)

  defp stream_format("vids", %{complete: true, payload: <<size::little-32, _::binary>> = data})
       when size >= 12 and size <= 65_536 and size <= byte_size(data) do
    header = BMPHeader.parse(binary_part(data, 0, size))
    compression = header[:compression_code]

    Map.merge(header, %{
      compression_fourcc:
        if(is_integer(compression) and compression > 255, do: <<compression::little-32>>),
      height: absolute(header[:signed_height]),
      top_down: is_integer(header[:signed_height]) and header.signed_height < 0,
      extension: prefix(binary_part(data, size, byte_size(data) - size))
    })
    |> format_palette(binary_part(data, size, byte_size(data) - size))
  end

  defp stream_format(_, _), do: nil

  defp format_palette(%{compression: compression} = header, extension)
       when compression in [:rgb, :rle4, :rle8, :bitfields, :alpha_bitfields] do
    {header, tail} = masks(header, extension)
    count = palette_count(header)
    width = header[:palette_entry_bytes] || 4
    retained = min(min(count, div(byte_size(tail), width)), 256)

    values =
      for <<entry::binary-size(^width) <- binary_part(tail, 0, retained * width)>>,
        do: palette_entry(entry)

    Map.merge(header, %{
      palette_count: count,
      palette: values,
      palette_complete: count == retained
    })
  end

  defp format_palette(header, _), do: header

  defp masks(
         %{header_size: 40, compression: :bitfields} = h,
         <<r::little-32, g::little-32, b::little-32, tail::binary>>
       ),
       do: {Map.put(h, :external_color_masks, %{red: r, green: g, blue: b}), tail}

  defp masks(
         %{header_size: 40, compression: :alpha_bitfields} = h,
         <<r::little-32, g::little-32, b::little-32, a::little-32, tail::binary>>
       ),
       do: {Map.put(h, :external_color_masks, %{red: r, green: g, blue: b, alpha: a}), tail}

  defp masks(%{header_size: 40, compression: compression} = h, _)
       when compression in [:bitfields, :alpha_bitfields],
       do: {Map.put(h, :external_color_masks_complete, false), <<>>}

  defp masks(h, tail), do: {h, tail}

  defp palette_count(%{colors_used: n}) when n > 0, do: n
  defp palette_count(%{bits_per_pixel: bpp}) when bpp in 1..8, do: Integer.pow(2, bpp)
  defp palette_count(_), do: 0

  defp palette_entry(<<b, g, r>>), do: %{red: r, green: g, blue: b}
  defp palette_entry(<<b, g, r, reserved>>), do: %{red: r, green: g, blue: b, reserved: reserved}

  defp video_properties(%{
         complete: true,
         payload: <<
           format::little-32,
           standard::little-32,
           refresh::little-32,
           htotal::little-32,
           vtotal::little-32,
           aspect_y::little-16,
           aspect_x::little-16,
           width::little-32,
           height::little-32,
           fields::little-32,
           tail::binary
         >>
       }) do
    count = min(min(fields, div(byte_size(tail), 32)), 16)

    records =
      for <<compressed_height::little-32, compressed_width::little-32, valid_height::little-32,
            valid_width::little-32, x::little-32, y::little-32, video_x::little-32,
            video_y::little-32 <- binary_part(tail, 0, count * 32)>> do
        %{
          compressed_height: compressed_height,
          compressed_width: compressed_width,
          valid_height: valid_height,
          valid_width: valid_width,
          valid_x_offset: x,
          valid_y_offset: y,
          video_x_offset: video_x,
          video_y_offset: video_y
        }
      end

    %{
      format_token: format,
      standard: standard,
      vertical_refresh_rate: refresh,
      horizontal_total: htotal,
      vertical_total: vtotal,
      aspect_ratio: {aspect_x, aspect_y},
      width_px: width,
      height_px: height,
      fields_per_frame: fields,
      fields: records,
      fields_complete: count == fields
    }
  end

  defp video_properties(_), do: nil

  defp charset(%{
         complete: true,
         payload:
           <<codepage::little-16, country::little-16, language::little-16, dialect::little-16,
             _::binary>>
       }),
       do: %{codepage: codepage, country_code: country, language: language, dialect: dialect}

  defp charset(_), do: nil

  defp info_tags(nodes) do
    nodes
    |> Enum.filter(&(&1.type == "INFO"))
    |> Enum.flat_map(fn list ->
      Enum.map(list.children, fn node ->
        %{id: node.id, offset: node.offset, value: text(node), raw: raw(node)}
      end)
    end)
  end

  defp text(%{complete: true, payload: data}) when byte_size(data) <= 4096,
    do: :binary.copy(hd(:binary.split(data, <<0>>)))

  defp text(_), do: nil

  defp raw(%{payload: data, size: size, complete: complete}),
    do: Map.merge(prefix(data), %{declared_size: size, complete: complete})

  defp raw(_), do: nil

  defp prefix(data),
    do: %{
      size: byte_size(data),
      prefix: :binary.copy(binary_part(data, 0, min(byte_size(data), 4096)))
    }

  defp flag?(flags, value), do: (flags &&& value) != 0
  defp ratio(n, d, scale) when d > 0 and scale > 0, do: n / d
  defp ratio(_, _, _), do: nil

  defp duration(streams, header, frames, primary) do
    durations = streams |> Enum.map(&stream_end/1) |> Enum.filter(&is_number/1)

    extended =
      if positive(frames) && primary[:time_base_seconds], do: frames * primary.time_base_seconds

    fallback =
      if not is_number(primary[:duration_seconds]) or primary[:duration_seconds] == 0,
        do: header_duration(header, frames)

    case Enum.filter([fallback, extended | durations], &is_number/1) do
      [] -> header_duration(header, frames)
      values -> Enum.max(values)
    end
  end

  defp stream_end(%{duration_seconds: duration, start_seconds: start})
       when is_number(duration) and duration > 0 and is_number(start), do: duration + start

  defp stream_end(_), do: nil

  defp header_duration(header, frames) do
    count = positive(frames) || positive(header[:total_frames])
    micros = positive(header[:microseconds_per_frame])
    if count && micros, do: count * micros / 1_000_000
  end
end
