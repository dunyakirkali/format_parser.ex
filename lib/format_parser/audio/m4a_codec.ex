defmodule FormatParser.Audio.M4ACodec do
  @moduledoc """
  Audio sample descriptions and codec initialization metadata from ISO BMFF.
  """

  alias FormatParser.Audio.{AACConfig, FLAC}
  alias FormatParser.Audio.M4ABoxes, as: Boxes

  @doc "Decodes the audio sample entries of an stsd box."
  @spec descriptions(map() | nil) :: [map()]
  def descriptions(nil), do: []
  def descriptions(box), do: box.children |> Enum.take(32) |> Enum.map(&description/1)

  defp description(
         %{
           type: type,
           data:
             <<_::48, reference::16, version::16, revision::16, vendor::32, channels::16,
               bits::16, compression::signed-16, packet_size::16, rate::32, rest::binary>>
         } = box
       ) do
    base = %{
      codec: :binary.copy(type),
      offset: box.offset,
      data_reference_index: reference,
      version: version,
      revision: revision,
      vendor: vendor,
      channel_count: channels,
      sample_size_bits: bits,
      compression_id: compression,
      packet_size: packet_size,
      sample_rate_hz: fixed(rate)
    }

    config = configs(box)

    base
    |> Map.merge(version_details(version, rest))
    |> Map.put(:configuration, config)
    |> effective(config)
  end

  defp description(box), do: %{codec: box.type, offset: box.offset, raw: Boxes.raw(box.data)}

  defp fixed(rate), do: if(rem(rate, 65_536) == 0, do: div(rate, 65_536), else: rate / 65_536)

  defp version_details(
         1,
         <<samples::32, bytes_packet::32, bytes_frame::32, bytes_sample::32, _::binary>>
       ) do
    %{
      samples_per_packet: samples,
      bytes_per_packet: bytes_packet,
      bytes_per_frame: bytes_frame,
      bytes_per_sample: bytes_sample
    }
  end

  defp version_details(
         2,
         <<struct_size::32, rate::binary-size(8), channels::32, marker::32, bits::32, flags::32,
           bytes_packet::32, frames_packet::32, _::binary>>
       ) do
    %{
      structure_size: struct_size,
      sample_rate_hz: float64(rate),
      channel_count: channels,
      v2_marker: marker,
      sample_size_bits: bits,
      format_specific_flags: flags,
      bytes_per_packet: bytes_packet,
      frames_per_packet: frames_packet
    }
  end

  defp version_details(_, _), do: %{}
  defp float64(<<value::float-64>>) when value > 0, do: value
  defp float64(_), do: nil

  defp configs(box) do
    boxes = (box.children ++ Boxes.descendants(box.children, "wave")) |> Enum.uniq_by(& &1.offset)

    Enum.flat_map(boxes, fn child ->
      if(child.type == "wave", do: child.children, else: [child])
    end)
    |> Enum.take(64)
    |> Enum.map(fn child -> %{type: child.type, offset: child.offset, value: config(child)} end)
  end

  defp config(%{type: "esds", data: <<version, flags::24, data::binary>>}) do
    %{version: version, flags: flags, descriptors: descriptors(data, 0, 64)}
  end

  defp config(%{
         type: "alac",
         data:
           <<_::32, frame::32, compat, bits, pb, mb, kb, channels, max_run::16,
             max_frame_bytes::32, bitrate::32, rate::32, _::binary>>
       }) do
    %{
      frame_length: frame,
      compatible_version: compat,
      bits_per_sample: bits,
      pb: pb,
      mb: mb,
      kb: kb,
      channels: channels,
      max_run: max_run,
      max_frame_bytes: max_frame_bytes,
      average_bitrate_bps: bitrate,
      sample_rate_hz: rate
    }
  end

  defp config(%{
         type: "dOps",
         data: <<version, channels, preskip::16, rate::32, gain::signed-16, family, rest::binary>>
       }) do
    %{
      version: version,
      channels: channels,
      pre_skip: preskip,
      input_sample_rate_hz: rate,
      output_gain_q8: gain,
      channel_mapping_family: family,
      mapping: opus_map(family, channels, rest),
      sample_rate_hz: 48_000
    }
  end

  defp config(%{type: "dfLa", data: <<_::32, rest::binary>>}) when byte_size(rest) <= 1_048_576 do
    FLAC.parse("fLaC" <> rest).intrinsics
  end

  defp config(%{type: "btrt", data: <<size::32, max::32, avg::32, _::binary>>}),
    do: %{buffer_size: size, max_bitrate_bps: max, average_bitrate_bps: avg}

  defp config(%{
         type: "chan",
         data: <<version, flags::24, tag::32, bitmap::32, count::32, rest::binary>>
       }) do
    n = min(count, min(256, div(byte_size(rest), 20)))

    descriptions =
      for <<label::32, flags::32, x::binary-size(4), y::binary-size(4),
            z::binary-size(4) <- binary_part(rest, 0, n * 20)>>,
          do: %{label: label, flags: flags, coordinates: [float32(x), float32(y), float32(z)]}

    %{
      version: version,
      flags: flags,
      layout_tag: tag,
      channel_bitmap: bitmap,
      declared_count: count,
      descriptions: descriptions,
      complete: n == count
    }
  end

  defp config(%{
         type: "dac3",
         data: <<rate::2, bsid::5, bsmod::3, acmod::3, lfe::1, bitrate_index::5, _::5, _::binary>>
       }) do
    %{
      sampling_frequency_code: rate,
      sample_rate_hz: Enum.at([48_000, 44_100, 32_000], rate),
      bitstream_id: bsid,
      bitstream_mode: bsmod,
      audio_coding_mode: acmod,
      lfe: lfe == 1,
      channels: Enum.at([2, 1, 2, 3, 3, 4, 4, 5], acmod) + lfe,
      bitrate_code: bitrate_index
    }
  end

  defp config(%{type: "sinf"} = box) do
    original = Boxes.data(Boxes.child(box, "frma"))
    scheme = Boxes.data(Boxes.child(box, "schm"))
    track_encryption = Boxes.descendants(box.children, "tenc") |> Enum.map(&Boxes.raw(&1.data))

    %{
      original_format: if(byte_size(original) == 4, do: :binary.copy(original)),
      scheme: scheme_info(scheme),
      track_encryption: track_encryption
    }
  end

  defp config(box), do: Boxes.raw(box.data)

  defp float32(<<value::float-32>>), do: value
  defp float32(<<bits::32>>), do: {:non_finite, bits}

  defp scheme_info(
         <<version, flags::24, scheme::binary-size(4), scheme_version::32, rest::binary>>
       ) do
    %{
      version: version,
      flags: flags,
      scheme: :binary.copy(scheme),
      scheme_version: scheme_version,
      uri_bytes: Boxes.raw(rest)
    }
  end

  defp scheme_info(_), do: nil

  defp opus_map(0, _, _), do: nil

  defp opus_map(_, channels, rest) do
    case rest do
      <<streams, coupled, map::binary-size(channels), _::binary>> ->
        %{stream_count: streams, coupled_count: coupled, mapping: :binary.bin_to_list(map)}

      _ ->
        Boxes.raw(rest)
    end
  end

  defp descriptors(_, depth, _) when depth > 4, do: []
  defp descriptors(_, _, 0), do: []

  defp descriptors(<<tag, rest::binary>>, depth, count) do
    with {size, payload} <- descriptor_length(rest, 0, 4),
         true <- size <= byte_size(payload) do
      <<body::binary-size(size), next::binary>> = payload

      [
        %{tag: tag, size: size, value: descriptor(tag, body, depth)}
        | descriptors(next, depth, count - 1)
      ]
    else
      _ -> [%{tag: tag, incomplete: true, raw: Boxes.raw(rest)}]
    end
  end

  defp descriptors(_, _, _), do: []

  defp descriptor_length(<<0::1, part::7, rest::binary>>, size, n) when n > 0,
    do: {size * 128 + part, rest}

  defp descriptor_length(<<1::1, part::7, rest::binary>>, size, n) when n > 1,
    do: descriptor_length(rest, size * 128 + part, n - 1)

  defp descriptor_length(_, _, _), do: nil

  defp descriptor(3, <<id::16, dependency::1, url::1, ocr::1, priority::5, rest::binary>>, depth) do
    with {depends, rest} <- optional_word(rest, dependency),
         {url_value, rest} <- optional_url(rest, url),
         {ocr_id, rest} <- optional_word(rest, ocr) do
      %{
        es_id: id,
        priority: priority,
        depends_on_es_id: depends,
        url: url_value,
        ocr_es_id: ocr_id,
        descriptors: descriptors(rest, depth + 1, 64)
      }
    else
      _ -> %{es_id: id, incomplete: true}
    end
  end

  defp descriptor(
         4,
         <<object, stream::6, upstream::1, reserved::1, buffer::24, max::32, avg::32,
           rest::binary>>,
         depth
       ) do
    %{
      object_type_indication: object,
      stream_type: stream,
      upstream: upstream == 1,
      reserved: reserved,
      buffer_size: buffer,
      max_bitrate_bps: max,
      average_bitrate_bps: avg,
      descriptors: descriptors(rest, depth + 1, 64)
    }
  end

  defp descriptor(5, data, _),
    do: %{audio_specific_config: audio_specific_config(data), raw: Boxes.raw(data)}

  defp descriptor(_, data, _), do: Boxes.raw(data)

  defp optional_word(rest, 0), do: {nil, rest}
  defp optional_word(<<value::16, rest::binary>>, 1), do: {value, rest}
  defp optional_word(_, _), do: nil

  defp optional_url(rest, 0), do: {nil, rest}

  defp optional_url(<<length, url::binary-size(length), rest::binary>>, 1),
    do: {:binary.copy(url), rest}

  defp optional_url(_, _), do: nil

  @doc "Decodes an AAC AudioSpecificConfig (also carried directly in FLV sequence headers)."
  @spec audio_specific_config(binary()) :: map() | nil
  def audio_specific_config(data) do
    with {type, rest} <- object_type(data),
         {rate, index, rest} <- sample_rate(rest),
         <<channels::4, rest::bitstring>> <- rest do
      main = %{
        audio_object_type: type,
        sample_rate_hz: rate,
        sampling_frequency_index: index,
        channel_configuration: channels,
        channels: AACConfig.channels(channels)
      }

      extension(type, rest, main)
    else
      _ -> nil
    end
  end

  defp object_type(<<31::5, type::6, rest::bitstring>>), do: {type + 32, rest}
  defp object_type(<<type::5, rest::bitstring>>), do: {type, rest}
  defp object_type(_), do: nil

  defp sample_rate(<<15::4, rate::24, rest::bitstring>>), do: {rate, 15, rest}

  defp sample_rate(<<index::4, rest::bitstring>>) when index < 13,
    do: {AACConfig.rate(index), index, rest}

  defp sample_rate(_), do: nil

  defp extension(type, rest, main) when type in [5, 29] do
    with {rate, index, rest} <- sample_rate(rest), {core_type, _} <- object_type(rest) do
      Map.merge(main, %{
        extension_audio_object_type: type,
        core_audio_object_type: core_type,
        extension_sample_rate_hz: rate,
        extension_sampling_frequency_index: index,
        output_sample_rate_hz: rate,
        output_channels: if(type == 29 and main.channels == 1, do: 2, else: main.channels)
      })
    else
      _ -> Map.put(main, :extension_incomplete, true)
    end
  end

  defp extension(_, _, main), do: main

  defp effective(base, config) do
    values = Enum.map(config, & &1.value)
    specific = Enum.find_value(values, &specific_config/1) || %{}
    rate = specific[:output_sample_rate_hz] || specific[:sample_rate_hz] || base.sample_rate_hz
    channels = specific[:output_channels] || specific[:channels] || base.channel_count

    Map.merge(base, %{
      effective_sample_rate_hz: rate,
      effective_channels: channels,
      effective_bits_per_sample: specific[:bits_per_sample] || pcm_bits(base)
    })
  end

  defp pcm_bits(%{codec: codec, sample_size_bits: bits})
       when codec in ["sowt", "twos", "lpcm", "in24", "in32", "fl32", "fl64"], do: bits

  defp pcm_bits(_), do: nil

  defp specific_config(%{descriptors: descriptors}), do: find_asc(descriptors)
  defp specific_config(%{streaminfo: stream}), do: stream
  defp specific_config(%{sample_rate_hz: _} = config), do: config
  defp specific_config(_), do: nil

  defp find_asc(descriptors) do
    Enum.find_value(descriptors, fn descriptor ->
      case descriptor[:value] do
        %{audio_specific_config: asc} -> asc
        %{descriptors: nested} -> find_asc(nested)
        _ -> nil
      end
    end)
  end
end
