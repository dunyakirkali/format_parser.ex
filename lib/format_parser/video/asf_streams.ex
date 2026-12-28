defmodule FormatParser.Video.ASFStreams do
  @moduledoc "ASF stream headers, formats, extended properties, and optional embedded stream headers."
  import Bitwise
  alias FormatParser.Audio.WAVFormat
  alias FormatParser.Video.{ASFBinary, ASFObjects}
  import ASFBinary, only: [raw: 1, take: 2, text: 1, records: 3]

  @doc "Reads an ASF Stream Properties payload."
  @spec stream(binary()) :: map() | nil
  def stream(
        <<type::binary-size(16), correction::binary-size(16), time::little-64,
          type_size::little-32, correction_size::little-32, flags::little-16, reserved::little-32,
          data::binary>>
      ) do
    kind = media(ASFObjects.guid(type))

    base = %{
      type: kind,
      type_guid: ASFObjects.guid(type),
      correction_guid: ASFObjects.guid(correction),
      time_offset_100ns: time,
      time_offset_seconds: time / 10_000_000,
      number: flags &&& 0x7F,
      encrypted: (flags &&& 0x8000) != 0,
      flags: flags,
      reserved: reserved,
      declared_type_data_size: type_size,
      declared_correction_size: correction_size
    }

    with {:ok, format, rest} <- take(data, type_size),
         {:ok, error, _} <- take(rest, correction_size) do
      Map.merge(base, %{
        complete: true,
        format: format(kind, format),
        format_raw: raw(format),
        error_correction: error_correction(ASFObjects.guid(correction), error)
      })
    else
      _ -> Map.put(base, :complete, false)
    end
  end

  def stream(_), do: nil

  @doc "Reads extended stream attributes and embedded stream properties (if present)."
  @spec extended(binary()) :: map() | nil
  def extended(
        <<start::little-64, finish::little-64, rate::little-32, buffer::little-32,
          fullness::little-32, alt_rate::little-32, alt_buffer::little-32,
          alt_fullness::little-32, max_size::little-32, flags::little-32, number::little-16,
          language::little-16, average::little-64, names::little-16, extensions::little-16,
          rest::binary>>
      ) do
    base = %{
      start_time_ms: start,
      end_time_ms: finish,
      data_bitrate: rate,
      buffer_size_ms: buffer,
      initial_buffer_fullness_ms: fullness,
      alternate_data_bitrate: alt_rate,
      alternate_buffer_size_ms: alt_buffer,
      alternate_initial_buffer_fullness_ms: alt_fullness,
      maximum_object_size: max_size,
      flags: flags,
      reliable: flag?(flags, 1),
      seekable: flag?(flags, 2),
      no_cleanpoints: flag?(flags, 4),
      resend_live_cleanpoints: flag?(flags, 8),
      number: number,
      language_index: language,
      average_time_per_frame_100ns: average,
      average_frame_rate: if(average > 0, do: 10_000_000 / average)
    }

    {names, tail} = records(rest, names, &name/1)

    {exts, tail} =
      if names.complete,
        do: records(tail, extensions, &extension/1),
        else: {%{declared_count: extensions, records: [], complete: false}, <<>>}

    embedded = if exts.complete, do: embedded(tail)

    Map.merge(base, %{
      names: names,
      payload_extensions: exts,
      embedded_stream: embedded,
      complete: names.complete and exts.complete and (tail == <<>> or embedded != nil)
    })
  end

  def extended(_), do: nil

  defp name(<<language::little-16, size::little-16, data::binary>>) do
    with {:ok, value, rest} <- take(data, size),
         do: {:ok, %{language_index: language, name: text(value)}, rest}
  end

  defp name(_), do: :error

  defp extension(<<guid::binary-size(16), size::little-16, info_size::little-32, data::binary>>) do
    with {:ok, info, rest} <- take(data, info_size),
         do: {:ok, %{guid: ASFObjects.guid(guid), size: size, information: raw(info)}, rest}
  end

  defp extension(_), do: :error

  defp embedded(<<id::binary-size(16), size::little-64, rest::binary>>)
       when size >= 24 and size - 24 == byte_size(rest) do
    if ASFObjects.kind(id) == :stream_properties, do: stream(rest)
  end

  defp embedded(_), do: nil

  defp media("F8699E40-5B4D-11CF-A8FD-00805F5C442B"), do: :audio
  defp media("BC19EFC0-5B4D-11CF-A8FD-00805F5C442B"), do: :video
  defp media("59DACFC0-59E6-11D0-A3AC-00A0C90348F6"), do: :command
  defp media("B61BE100-5B4E-11CF-A8FD-00805F5C442B"), do: :jfif
  defp media("35907DE0-E415-11CF-A917-00805F5C442B"), do: :degradable_jpeg
  defp media("91BD222C-F21C-497A-8B6D-5AA86BFC0185"), do: :file_transfer
  defp media("3AFB65E2-47EF-40F2-AC2C-70A90D71D343"), do: :binary
  defp media(_), do: :unknown

  defp format(:audio, data) do
    case WAVFormat.parse(binary_part(data, 0, min(4096, byte_size(data))), :little) do
      %{format_tag: tag} = value -> Map.put(value, :codec, audio_codec(tag, value.codec))
      _ -> nil
    end
  end

  defp format(
         :video,
         <<width::little-32, height::little-32, reserved, size::little-16, data::binary>>
       ) do
    base = %{width_px: width, height_px: height, reserved: reserved, declared_format_size: size}

    case take(data, size) do
      {:ok, dib, _} -> Map.merge(base, %{bitmap_info: bitmap(dib), complete: true})
      _ -> Map.put(base, :complete, false)
    end
  end

  defp format(:jfif, <<width::little-32, height::little-32, reserved::little-32, _::binary>>),
    do: %{width_px: width, height_px: height, reserved: reserved}

  defp format(
         :degradable_jpeg,
         <<width::little-32, height::little-32, a::little-16, b::little-16, c::little-16,
           length::little-16, data::binary>>
       ),
       do: %{
         width_px: width,
         height_px: height,
         reserved: {a, b, c},
         interchange_data_size: length,
         interchange_data_complete: length <= byte_size(data)
       }

  defp format(
         kind,
         <<major::binary-size(16), subtype::binary-size(16), fixed::little-32,
           temporal::little-32, sample_size::little-32, format_type::binary-size(16),
           size::little-32, data::binary>>
       )
       when kind in [:binary, :file_transfer] do
    %{
      major_guid: ASFObjects.guid(major),
      subtype_guid: ASFObjects.guid(subtype),
      fixed_size_samples: fixed == 1,
      temporal_compression: temporal == 1,
      sample_size: sample_size,
      format_type_guid: ASFObjects.guid(format_type),
      declared_format_size: size,
      complete: size <= byte_size(data),
      format_data: raw(binary_part(data, 0, min(size, byte_size(data))))
    }
  end

  defp format(_, _), do: nil

  defp bitmap(
         <<size::little-32, width::little-signed-32, height::little-signed-32, planes::little-16,
           bpp::little-16, compression::little-32, image_size::little-32, xppm::little-signed-32,
           yppm::little-signed-32, colors::little-32, important::little-32, extra::binary>>
       ) do
    %{
      declared_size: size,
      width_px: width,
      signed_height: height,
      height_px: abs(height),
      planes: planes,
      bits_per_pixel: bpp,
      compression_code: compression,
      compression_fourcc: if(compression > 255, do: <<compression::little-32>>),
      image_size: image_size,
      x_pixels_per_meter: xppm,
      y_pixels_per_meter: yppm,
      colors_used: colors,
      important_colors: important,
      codec_specific_data: raw(extra)
    }
  end

  defp bitmap(_), do: nil

  defp audio_codec(0x160, _), do: :wmav1
  defp audio_codec(0x161, _), do: :wmav2
  defp audio_codec(0x162, _), do: :wma_pro
  defp audio_codec(0x163, _), do: :wma_lossless
  defp audio_codec(0xA, _), do: :wma_voice
  defp audio_codec(_, codec), do: codec

  defp error_correction(
         "BFC3CD50-618F-11CF-8BB2-00AA00B4E220",
         <<span, packet::little-16, chunk::little-16, silence::little-16, rest::binary>>
       ) do
    %{
      kind: :audio_spread,
      span: span,
      virtual_packet_length: packet,
      virtual_chunk_length: chunk,
      silence_data_length: silence,
      complete: silence <= byte_size(rest)
    }
  end

  defp error_correction("20FB5700-5B55-11CF-A8FD-00805F5C442B", data),
    do: %{kind: :none, size: byte_size(data)}

  defp error_correction(_, data), do: %{kind: :unknown, size: byte_size(data)}

  defp flag?(flags, bit), do: (flags &&& bit) != 0
end
