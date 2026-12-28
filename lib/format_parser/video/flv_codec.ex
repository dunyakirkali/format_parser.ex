defmodule FormatParser.Video.FLVCodec do
  @moduledoc """
  Legacy FLV and Enhanced RTMP audio/video tag envelopes. Coded payloads
  are not decoded. Only format headers and sequence configuration are inspected.
  """
  alias FormatParser.Audio.{FLACMetadata, M4ACodec, MP3Frames}
  alias FormatParser.Video.{BMFFCodec, FLVGeometry}

  @audio %{
    0 => :pcm_native,
    1 => :adpcm,
    2 => :mp3,
    3 => :pcm_little_endian,
    4 => :nellymoser_16khz,
    5 => :nellymoser_8khz,
    6 => :nellymoser,
    7 => :alaw,
    8 => :mulaw,
    10 => :aac,
    11 => :speex,
    14 => :mp3_8khz,
    15 => :device_specific
  }
  @video %{
    2 => :sorenson_h263,
    3 => :screen_video,
    4 => :vp6,
    5 => :vp6_alpha,
    6 => :screen_video_2,
    7 => :avc
  }
  @audio_fourcc %{
    "mp4a" => :aac,
    "Opus" => :opus,
    ".mp3" => :mp3,
    "fLaC" => :flac,
    "ac-3" => :ac3,
    "ec-3" => :eac3
  }
  @video_fourcc %{
    "avc1" => :avc,
    "hvc1" => :hevc,
    "vvc1" => :vvc,
    "av01" => :av1,
    "vp08" => :vp8,
    "vp09" => :vp9
  }

  @doc "Reads one media tag; enhanced multitrack tags can return several observations."
  @spec read(:audio | :video, binary()) :: %{tracks: [map()], complete: boolean()}
  def read(:audio, <<9::4, packet::4, data::binary>>), do: enhanced(:audio, packet, nil, data)

  def read(:video, <<1::1, frame::3, packet::4, data::binary>>),
    do: enhanced(:video, packet, frame, data)

  def read(:audio, <<codec::4, rate::2, size::1, channels::1, data::binary>>) do
    base = %{
      kind: :audio,
      track_id: 0,
      enhanced: false,
      codec_id: codec,
      codec: Map.get(@audio, codec, :unknown),
      header_sample_rate_hz: Enum.at([5512.5, 11_025, 22_050, 44_100], rate),
      header_bits_per_sample: if(size == 1, do: 16, else: 8),
      header_channels: channels + 1
    }

    single(legacy_audio(base, data))
  end

  def read(:video, <<frame::4, codec::4, data::binary>>) do
    base = %{
      kind: :video,
      track_id: 0,
      enhanced: false,
      codec_id: codec,
      codec: Map.get(@video, codec, :unknown),
      frame_type: frame
    }

    single(legacy_video(base, data))
  end

  def read(:audio, <<>>),
    do: %{
      tracks: [%{kind: :audio, track_id: 0, packet: :silence, complete: true}],
      complete: true
    }

  def read(_, _), do: %{tracks: [], complete: false}

  defp single(value), do: %{tracks: [value], complete: value.complete}

  defp legacy_audio(%{codec: :aac} = base, <<0, data::binary>>), do: sequence(base, data)
  defp legacy_audio(%{codec: :aac} = base, <<1, _::binary>>), do: packet(base, :coded)
  defp legacy_audio(%{codec: :aac} = base, _), do: invalid(base)

  defp legacy_audio(%{codec: codec} = base, data) when codec in [:mp3, :mp3_8khz] do
    base |> Map.put(:header, MP3Frames.header(data)) |> packet(:coded)
  end

  defp legacy_audio(%{codec: :unknown} = base, _), do: invalid(base)

  defp legacy_audio(base, _) do
    rate =
      case base.codec do
        :nellymoser_16khz -> 16_000
        :nellymoser_8khz -> 8000
        :speex -> 16_000
        _ -> base.header_sample_rate_hz
      end

    channels =
      if base.codec in [:nellymoser_16khz, :nellymoser_8khz, :speex],
        do: 1,
        else: base.header_channels

    base
    |> Map.merge(%{
      header: %{
        sample_rate_hz: rate,
        channels: channels,
        bits_per_sample:
          if(base.codec in [:pcm_native, :pcm_little_endian], do: base.header_bits_per_sample)
      }
    })
    |> packet(:coded)
  end

  defp legacy_video(%{frame_type: 5} = base, <<command, _::binary>>),
    do: base |> Map.put(:command, command) |> packet(:command)

  defp legacy_video(%{frame_type: 5} = base, _), do: invalid(base)

  defp legacy_video(%{codec: :avc} = base, <<0, _::signed-24, data::binary>>),
    do: sequence(base, data)

  defp legacy_video(%{codec: :avc} = base, <<1, offset::signed-24, _::binary>>),
    do: base |> Map.put(:composition_time_ms, offset) |> packet(:coded)

  defp legacy_video(%{codec: :avc} = base, <<2, _::signed-24, _::binary>>),
    do: packet(base, :sequence_end)

  defp legacy_video(%{codec: :avc} = base, _), do: invalid(base)

  defp legacy_video(%{codec: :unknown} = base, _), do: invalid(base)

  defp legacy_video(base, data),
    do: base |> Map.put(:header, video_header(base.codec, data)) |> packet(:coded)

  defp video_header(:sorenson_h263, <<1::17, version::5, reference, size::3, data::bitstring>>) do
    {w, h} = sorenson_dimensions(size, data)
    %{version: version, temporal_reference: reference, size_code: size, width_px: w, height_px: h}
  end

  defp video_header(codec, <<bw::4, w::12, bh::4, h::12, _::binary>>)
       when codec in [:screen_video, :screen_video_2],
       do: %{width_px: w, height_px: h, block_width: 16 * (bw + 1), block_height: 16 * (bh + 1)}

  defp video_header(codec, <<horizontal::4, vertical::4, _::binary>>)
       when codec in [:vp6, :vp6_alpha],
       do: %{horizontal_adjustment: horizontal, vertical_adjustment: vertical}

  defp video_header(_, _), do: nil

  defp sorenson_dimensions(0, <<w, h, _::bitstring>>), do: {w, h}
  defp sorenson_dimensions(1, <<w::16, h::16, _::bitstring>>), do: {w, h}
  defp sorenson_dimensions(2, _), do: {352, 288}
  defp sorenson_dimensions(3, _), do: {176, 144}
  defp sorenson_dimensions(4, _), do: {128, 96}
  defp sorenson_dimensions(5, _), do: {320, 240}
  defp sorenson_dimensions(6, _), do: {160, 120}
  defp sorenson_dimensions(_, _), do: {nil, nil}

  defp enhanced(kind, packet_id, frame, data) do
    case modifiers(packet_id, data, [], 8) do
      {:ok, id, rest, mods} -> enhanced_header(kind, id, frame, rest, mods)
      :error -> %{tracks: [], complete: false}
    end
  end

  defp modifiers(7, _, _, 0), do: :error

  defp modifiers(7, <<255, size::16, rest::binary>>, acc, left),
    do: modifier(size + 1, rest, acc, left)

  defp modifiers(7, <<size, rest::binary>>, acc, left) when size < 255,
    do: modifier(size + 1, rest, acc, left)

  defp modifiers(7, _, _, _), do: :error
  defp modifiers(packet, data, acc, _), do: {:ok, packet, data, Enum.reverse(acc)}

  defp modifier(size, data, acc, left) when byte_size(data) >= size + 1 do
    <<value::binary-size(^size), type::4, packet::4, rest::binary>> = data

    mod =
      case {type, value} do
        {0, <<ns::24, _::binary>>} when ns <= 999_999 -> %{type: type, timestamp_offset_ns: ns}
        _ -> %{type: type, size: size, unsupported: true}
      end

    modifiers(packet, rest, [mod | acc], left - 1)
  end

  defp modifier(_, _, _, _), do: :error

  defp enhanced_header(:video, id, 5, <<command, _::binary>>, mods) when id != 4 do
    single(%{
      kind: :video,
      enhanced: true,
      track_id: 0,
      packet: :command,
      command: command,
      frame_type: 5,
      modifiers: mods,
      complete: true
    })
  end

  defp enhanced_header(kind, id, frame, data, mods) do
    multitrack_id = if kind == :audio, do: 5, else: 6
    base = %{kind: kind, enhanced: true, frame_type: frame, packet_type: id, modifiers: mods}
    if id == multitrack_id, do: multitrack(base, data), else: single_enhanced(base, data)
  end

  defp single_enhanced(base, <<fourcc::binary-size(4), data::binary>>),
    do: single(enhanced_packet(base, fourcc, 0, data))

  defp single_enhanced(base, _), do: single(invalid(Map.put(base, :track_id, 0)))

  defp multitrack(base, <<0::4, packet::4, fourcc::binary-size(4), track, data::binary>>),
    do: single(enhanced_packet(Map.put(base, :packet_type, packet), fourcc, track, data))

  defp multitrack(base, <<1::4, packet::4, fourcc::binary-size(4), data::binary>>),
    do: track_loop(Map.put(base, :packet_type, packet), data, fourcc, [], 32)

  defp multitrack(base, <<2::4, packet::4, data::binary>>),
    do: track_loop(Map.put(base, :packet_type, packet), data, nil, [], 32)

  defp multitrack(_, _), do: %{tracks: [], complete: false}

  defp track_loop(_, <<>>, _, acc, _),
    do: %{tracks: Enum.reverse(acc), complete: acc != [] and Enum.all?(acc, & &1.complete)}

  defp track_loop(_, _, _, acc, 0), do: %{tracks: Enum.reverse(acc), complete: false}

  defp track_loop(base, <<fourcc::binary-size(4), data::binary>>, nil, acc, left),
    do: track_chunk(base, data, fourcc, nil, acc, left)

  defp track_loop(base, data, shared, acc, left) when is_binary(shared),
    do: track_chunk(base, data, shared, shared, acc, left)

  defp track_loop(_, _, _, acc, _), do: %{tracks: Enum.reverse(acc), complete: false}

  defp track_chunk(base, <<id, size::24, data::binary>>, fourcc, shared, acc, left)
       when size <= byte_size(data) do
    <<body::binary-size(^size), rest::binary>> = data
    track_loop(base, rest, shared, [enhanced_packet(base, fourcc, id, body) | acc], left - 1)
  end

  defp track_chunk(_, _, _, _, acc, _), do: %{tracks: Enum.reverse(acc), complete: false}

  defp enhanced_packet(base, fourcc, id, data) do
    map = if base.kind == :audio, do: @audio_fourcc, else: @video_fourcc

    base =
      Map.merge(base, %{
        track_id: id,
        codec_id: :binary.copy(fourcc),
        codec: Map.get(map, fourcc, :unknown)
      })

    if base.codec == :unknown or Enum.any?(base.modifiers, & &1[:unsupported]),
      do: invalid(base),
      else: decode_packet(base, data)
  end

  defp decode_packet(%{packet_type: 0} = base, data), do: sequence(base, data)
  defp decode_packet(%{packet_type: 2} = base, _), do: packet(base, :sequence_end)

  defp decode_packet(%{kind: :video, packet_type: 1, codec: codec} = base, data)
       when codec in [:avc, :hevc, :vvc] do
    case data do
      <<offset::signed-24, _::binary>> ->
        base |> Map.put(:composition_time_ms, offset) |> packet(:coded)

      _ ->
        invalid(base)
    end
  end

  defp decode_packet(%{kind: :audio, packet_type: 1, codec: :mp3} = base, data),
    do: base |> Map.put(:header, MP3Frames.header(data)) |> packet(:coded)

  defp decode_packet(%{packet_type: 1} = base, _), do: packet(base, :coded)
  defp decode_packet(%{kind: :video, packet_type: 3} = base, _), do: packet(base, :coded)

  defp decode_packet(%{kind: :video, packet_type: 4} = base, data),
    do: base |> Map.put(:metadata_data, data) |> packet(:metadata)

  defp decode_packet(%{kind: :audio, packet_type: 4} = base, data) do
    header = multichannel(data)

    if header[:complete] == false,
      do: invalid(base),
      else: base |> Map.put(:header, header) |> packet(:channel_config)
  end

  defp decode_packet(%{kind: :video, packet_type: 5} = base, data),
    do: base |> Map.put(:configuration_data, data) |> packet(:mpeg2ts_sequence_start)

  defp decode_packet(base, _), do: invalid(base)

  defp multichannel(<<0, count, _::binary>>), do: %{channel_order: :unspecified, channels: count}

  defp multichannel(<<1, count, mask::32, _::binary>>),
    do: %{channel_order: :native, channels: count, channel_mask: mask}

  defp multichannel(<<2, count, mapping::binary-size(count), _::binary>>),
    do: %{channel_order: :custom, channels: count, channel_mapping: :binary.bin_to_list(mapping)}

  defp multichannel(_), do: %{complete: false}

  defp sequence(base, data),
    do: base |> Map.put(:configuration_data, data) |> packet(:sequence_start)

  defp packet(base, packet), do: Map.merge(base, %{packet: packet, complete: true})
  defp invalid(base), do: Map.merge(base, %{packet: :unknown, complete: false})

  @doc "Decodes bounded codec initialization metadata from a sequence header."
  @spec configuration(atom(), binary()) :: map() | nil
  def configuration(:aac, data), do: M4ACodec.audio_specific_config(data)
  def configuration(:avc, data), do: config_geometry(:avc, "avcC", data)
  def configuration(:hevc, data), do: config_geometry(:hevc, "hvcC", data)
  def configuration(:av1, data), do: BMFFCodec.decoder_configuration("av1C", data)

  def configuration(codec, data) when codec in [:vp8, :vp9],
    do: BMFFCodec.decoder_configuration("vpcC", <<1, 0::24, data::binary>>)

  def configuration(
        :opus,
        <<"OpusHead", version, channels, preskip::little-16, rate::little-32,
          gain::little-signed-16, family, rest::binary>>
      ) do
    base = %{
      version: version,
      channels: channels,
      pre_skip_samples: preskip,
      input_sample_rate: rate,
      output_sample_rate_hz: 48_000,
      output_gain_q8: gain,
      mapping_family: family
    }

    case {family, rest} do
      {0, _} ->
        base

      {_, <<streams, coupled, map::binary-size(channels), _::binary>>} ->
        Map.merge(base, %{
          stream_count: streams,
          coupled_count: coupled,
          channel_mapping: :binary.bin_to_list(map)
        })

      _ ->
        Map.put(base, :complete, false)
    end
  end

  def configuration(:flac, <<"fLaC", _::1, 0::7, 34::24, data::binary-size(34), _::binary>>) do
    {info, _, _} = FLACMetadata.parse(0, data, 8, 0)
    info
  end

  def configuration(_, _), do: nil

  defp config_geometry(codec, type, data) do
    case BMFFCodec.decoder_configuration(type, data) do
      value when is_map(value) -> Map.put(value, :geometry, FLVGeometry.dimensions(codec, data))
      _ -> nil
    end
  end
end
