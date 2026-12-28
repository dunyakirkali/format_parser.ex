defmodule FormatParser.Video.Matroska do
  @moduledoc """
  Matroska/WebM container metadata, based on RFC 8794 and RFC 9559.
  No media samples, attachments, subtitle text or encryption are decoded.
  """
  alias FormatParser.Audio.FLACMetadata
  alias FormatParser.Video
  alias FormatParser.Video.EBML

  @doc "Parses a Matroska or WebM EBML document."
  @spec parse(binary()) :: Video.t() | {:error, binary()}
  def parse(file) do
    %{elements: elements, complete: complete} = EBML.read(file)
    header = elements |> child(0x1A45DFA3) |> fields()

    case header[:doc_type] do
      "webm" -> video(:webm, header, elements, complete)
      "matroska" -> video(:mkv, header, elements, complete)
      nil -> video(:mkv, header, elements, complete)
      _ -> {:error, file}
    end
  end

  defp video(format, header, elements, complete) do
    segment = child(elements, 0x18538067)
    info = segment |> children() |> child(0x1549A966) |> fields() |> timing()

    tracks =
      segment
      |> children()
      |> child(0x1654AE6B)
      |> children()
      |> select(0xAE)
      |> Enum.map(&track/1)

    visual = Enum.filter(tracks, &(&1[:track_type] == 1))

    primary =
      Enum.find(visual, &(&1[:enabled] and &1[:default])) || Enum.find(visual, & &1[:enabled]) ||
        List.first(visual) || %{}

    geometry = primary[:video] || %{}

    %Video{
      format: format,
      width_px: geometry[:pixel_width],
      height_px: geometry[:pixel_height],
      intrinsics: %{
        ebml: header,
        info: info,
        tracks: tracks,
        primary_video_track: primary[:number],
        tags: group(segment, 0x1254C367, 0x7373),
        chapters: group(segment, 0x1043A770, 0x45B9),
        attachments: group(segment, 0x1941A469, 0x61A7),
        seek_entries: group(segment, 0x114D9B74, 0x4DBB),
        cues: group(segment, 0x1C53BB6B, 0xBB),
        elements: Enum.map(children(segment), &inventory/1),
        complete: complete and segment != nil
      }
    }
  end

  defp group(segment, master, entry) do
    segment
    |> children()
    |> select(master)
    |> Enum.flat_map(fn node ->
      node |> children() |> select(entry) |> Enum.map(&fields/1)
    end)
  end

  defp track(node) do
    value = fields(node)

    value
    |> Map.put_new(:enabled, true)
    |> Map.put_new(:default, true)
    |> Map.put_new(:forced, false)
    |> Map.put_new(:language, "eng")
    |> Map.update(:audio, nil, fn audio ->
      audio = audio |> Map.put_new(:sampling_frequency, 8000.0) |> Map.put_new(:channels, 1)
      Map.put_new(audio, :output_sampling_frequency, audio.sampling_frequency)
    end)
    |> Map.update(:video, nil, &geometry/1)
    |> Map.put(:default_frame_rate, frame_rate(value[:default_duration_ns]))
    |> Map.put(:codec_configuration, codec(value[:codec_id], value[:codec_private]))
  end

  defp geometry(v) do
    width = v[:pixel_width]
    height = v[:pixel_height]

    v
    |> Map.put_new(:display_unit, 0)
    |> Map.put_new(
      :display_width,
      cropped(width, v[:crop_left], v[:crop_right], v[:display_unit])
    )
    |> Map.put_new(
      :display_height,
      cropped(height, v[:crop_top], v[:crop_bottom], v[:display_unit])
    )
  end

  defp cropped(value, first, last, unit) when is_integer(value) and unit in [nil, 0] do
    result = value - (first || 0) - (last || 0)
    if result > 0, do: result
  end

  defp cropped(_, _, _, _), do: nil

  defp frame_rate(ns) when is_integer(ns) and ns > 0, do: 1_000_000_000 / ns
  defp frame_rate(_), do: nil

  defp timing(info) do
    scale = Map.get(info, :timestamp_scale_ns, 1_000_000)
    duration = info[:duration_ticks]

    seconds =
      duration_seconds(duration, scale)

    Map.merge(info, %{timestamp_scale_ns: scale, duration_seconds: seconds})
  end

  defp duration_seconds(duration, scale)
       when is_number(duration) and duration >= 0 and scale > 0 do
    duration * (scale / 1_000_000_000)
  rescue
    ArithmeticError -> nil
  end

  defp duration_seconds(_, _), do: nil

  defp codec("A_OPUS", %{
         prefix:
           <<"OpusHead", version, channels, preskip::little-16, rate::little-32,
             gain::little-signed-16, family, _::binary>>
       }) do
    %{
      version: version,
      channels: channels,
      pre_skip_samples: preskip,
      input_sample_rate: rate,
      output_gain_q8: gain,
      mapping_family: family
    }
  end

  defp codec("V_MPEG4/ISO/AVC", %{
         prefix: <<version, profile, compatibility, level, _::6, nal::2, _::binary>>
       }) do
    %{
      version: version,
      profile: profile,
      compatibility: compatibility,
      level: level,
      nal_length_size: nal + 1
    }
  end

  defp codec("V_MPEGH/ISO/HEVC", %{
         prefix:
           <<version, space::2, tier::1, profile::5, compatibility::32, constraints::48, level,
             _::binary>>
       }) do
    %{
      version: version,
      profile_space: space,
      tier: tier,
      profile: profile,
      compatibility: compatibility,
      constraints: constraints,
      level: level
    }
  end

  defp codec("V_AV1", %{
         prefix:
           <<1::1, version::7, profile::3, level::5, tier::1, high_depth::1, twelve::1, mono::1,
             x::1, y::1, chroma::2, _::binary>>
       }) do
    %{
      version: version,
      profile: profile,
      level: level,
      tier: tier,
      bit_depth: if(high_depth == 0, do: 8, else: if(twelve == 1, do: 12, else: 10)),
      monochrome: mono == 1,
      subsampling_x: x,
      subsampling_y: y,
      chroma_sample_position: chroma
    }
  end

  defp codec("A_FLAC", %{
         prefix: <<"fLaC", _last::1, 0::7, 34::24, data::binary-size(34), _::binary>>
       }) do
    {streaminfo, _, _} = FLACMetadata.parse(0, data, 8, 0)
    streaminfo
  end

  defp codec("A_VORBIS", %{prefix: <<2, rest::binary>>}) do
    with {:ok, first_size, tail} <- lace_size(rest, 0),
         {:ok, _, packets} <- lace_size(tail, 0),
         true <- first_size >= 30 and first_size <= byte_size(packets),
         <<1, "vorbis", version::little-32, channels, rate::little-32, max::little-signed-32,
           nominal::little-signed-32, min::little-signed-32, large::4, small::4, framing,
           _::binary>> <- packets do
      %{
        version: version,
        channels: channels,
        sample_rate_hz: rate,
        maximum_bitrate: max,
        nominal_bitrate: nominal,
        minimum_bitrate: min,
        block_size_small: Integer.pow(2, small),
        block_size_large: Integer.pow(2, large),
        framing: framing
      }
    else
      _ -> nil
    end
  end

  defp codec(_, _), do: nil

  defp lace_size(<<255, rest::binary>>, sum), do: lace_size(rest, sum + 255)
  defp lace_size(<<size, rest::binary>>, sum), do: {:ok, sum + size, rest}
  defp lace_size(_, _), do: nil

  defp select(nodes, id), do: Enum.filter(nodes, &(&1.id == id))
  defp child(nodes, id), do: Enum.find(nodes, &(&1.id == id))
  defp children(nil), do: []
  defp children(node), do: node.children
  defp inventory(node), do: Map.take(node, [:id, :offset, :declared_size, :size, :complete])

  # Names and representations of the metadata elements. Repeated master fields
  # are arrays, including nested tags and chapter atoms.
  @schema %{
    0x4286 => {:ebml_version, :uint},
    0x42F7 => {:ebml_read_version, :uint},
    0x42F2 => {:max_id_length, :uint},
    0x42F3 => {:max_size_length, :uint},
    0x4287 => {:doc_type_version, :uint},
    0x4285 => {:doc_type_read_version, :uint},
    0x2AD7B1 => {:timestamp_scale_ns, :uint},
    0x73C5 => {:uid, :uint},
    0xD7 => {:number, :uint},
    0x83 => {:track_type, :uint},
    0x23E383 => {:default_duration_ns, :uint},
    0x234E7A => {:default_decoded_field_duration_ns, :uint},
    0x56AA => {:codec_delay_ns, :uint},
    0x56BB => {:seek_preroll_ns, :uint},
    0x55EE => {:max_block_addition_id, :uint},
    0x6DE7 => {:min_cache, :uint},
    0x6DF8 => {:max_cache, :uint},
    0xB0 => {:pixel_width, :uint},
    0xBA => {:pixel_height, :uint},
    0x54AA => {:crop_bottom, :uint},
    0x54BB => {:crop_top, :uint},
    0x54CC => {:crop_left, :uint},
    0x54DD => {:crop_right, :uint},
    0x54B0 => {:display_width, :uint},
    0x54BA => {:display_height, :uint},
    0x54B2 => {:display_unit, :uint},
    0x9A => {:interlaced, :uint},
    0x9D => {:field_order, :uint},
    0x53B8 => {:stereo_mode, :uint},
    0x53C0 => {:alpha_mode, :uint},
    0x54B3 => {:aspect_ratio_type, :uint},
    0x55B1 => {:matrix_coefficients, :uint},
    0x55B2 => {:bits_per_channel, :uint},
    0x55B3 => {:chroma_subsampling_horz, :uint},
    0x55B4 => {:chroma_subsampling_vert, :uint},
    0x55B5 => {:cb_subsampling_horz, :uint},
    0x55B6 => {:cb_subsampling_vert, :uint},
    0x55B7 => {:chroma_siting_horz, :uint},
    0x55B8 => {:chroma_siting_vert, :uint},
    0x55B9 => {:range, :uint},
    0x55BA => {:transfer_characteristics, :uint},
    0x55BB => {:primaries, :uint},
    0x55BC => {:max_cll, :uint},
    0x55BD => {:max_fall, :uint},
    0x7671 => {:projection_type, :uint},
    0x9F => {:channels, :uint},
    0x6264 => {:bit_depth, :uint},
    0x52F1 => {:emphasis, :uint},
    0x5031 => {:encoding_order, :uint},
    0x5032 => {:encoding_scope, :uint},
    0x5033 => {:encoding_type, :uint},
    0x4254 => {:compression_algorithm, :uint},
    0x47E1 => {:encryption_algorithm, :uint},
    0x47E8 => {:aes_cipher_mode, :uint},
    0x53AC => {:seek_position, :uint},
    0xB3 => {:cue_time, :uint},
    0xF7 => {:cue_track, :uint},
    0xF1 => {:cluster_position, :uint},
    0xF0 => {:relative_position, :uint},
    0xB2 => {:cue_duration, :uint},
    0x5378 => {:block_number, :uint},
    0xEA => {:codec_state, :uint},
    0x96 => {:cue_ref_time, :uint},
    0x97 => {:cue_ref_cluster, :uint},
    0x535F => {:cue_ref_number, :uint},
    0xEB => {:cue_ref_codec_state, :uint},
    0x46AE => {:file_uid, :uint},
    0x45BC => {:edition_uid, :uint},
    0x73C4 => {:chapter_uid, :uint},
    0x91 => {:start_ns, :uint},
    0x92 => {:end_ns, :uint},
    0x6EBC => {:chapter_segment_edition_uid, :uint},
    0x68CA => {:target_type_value, :uint},
    0x63C5 => {:target_track_uids, {:repeated, :uint}},
    0x63C9 => {:target_edition_uids, {:repeated, :uint}},
    0x63C4 => {:target_chapter_uids, {:repeated, :uint}},
    0x63C6 => {:target_attachment_uids, {:repeated, :uint}},
    0x63C7 => {:target_block_addition_ids, {:repeated, :uint}},
    0x66FC => {:translate_edition_uids, {:repeated, :uint}},
    0x66BF => {:translate_codec, :uint},
    0x41F0 => {:block_add_id_value, :uint},
    0x41E7 => {:block_add_id_type, :uint},
    0xB9 => {:enabled, :bool},
    0x88 => {:default, :bool},
    0x55AA => {:forced, :bool},
    0x9C => {:lacing, :bool},
    0x55AB => {:hearing_impaired, :bool},
    0x55AC => {:visual_impaired, :bool},
    0x55AD => {:text_descriptions, :bool},
    0x55AE => {:original, :bool},
    0x55AF => {:commentary, :bool},
    0x45BD => {:edition_hidden, :bool},
    0x45DB => {:edition_default, :bool},
    0x45DD => {:edition_ordered, :bool},
    0x98 => {:chapter_hidden, :bool},
    0x4598 => {:chapter_enabled, :bool},
    0x4484 => {:tag_default, :bool},
    0x4282 => {:doc_type, :text},
    0x7BA9 => {:title, :text},
    0x4D80 => {:muxing_app, :text},
    0x5741 => {:writing_app, :text},
    0x7384 => {:segment_filename, :text},
    0x3C83AB => {:prev_filename, :text},
    0x3E83BB => {:next_filename, :text},
    0x536E => {:name, :text},
    0x22B59C => {:language, :text},
    0x22B59D => {:language_bcp47, :text},
    0x86 => {:codec_id, :text},
    0x258688 => {:codec_name, :text},
    0x3A9697 => {:codec_settings, :text},
    0x3B4040 => {:codec_info_url, :text},
    0x26B240 => {:codec_download_url, :text},
    0x466E => {:filename, :text},
    0x467E => {:description, :text},
    0x4660 => {:media_type, :text},
    0x5654 => {:chapter_string_uid, :text},
    0x85 => {:chapter_title, :text},
    0x437C => {:chapter_languages, {:repeated, :text}},
    0x437D => {:chapter_language_bcp47s, {:repeated, :text}},
    0x437E => {:chapter_countrys, {:repeated, :text}},
    0x63CA => {:target_type, :text},
    0x45A3 => {:tag_name, :text},
    0x447A => {:tag_language, :text},
    0x447B => {:tag_language_bcp47, :text},
    0x4487 => {:tag_string, :text},
    0x41A4 => {:block_add_id_name, :text},
    0x4489 => {:duration_ticks, :float},
    0x23314F => {:track_timestamp_scale, :float},
    0xB5 => {:sampling_frequency, :float},
    0x78B5 => {:output_sampling_frequency, :float},
    0x2383E3 => {:frame_rate, :float},
    0x55D1 => {:primary_r_x, :float},
    0x55D2 => {:primary_r_y, :float},
    0x55D3 => {:primary_g_x, :float},
    0x55D4 => {:primary_g_y, :float},
    0x55D5 => {:primary_b_x, :float},
    0x55D6 => {:primary_b_y, :float},
    0x55D7 => {:white_point_x, :float},
    0x55D8 => {:white_point_y, :float},
    0x55D9 => {:luminance_max, :float},
    0x55DA => {:luminance_min, :float},
    0x7673 => {:projection_pose_yaw, :float},
    0x7674 => {:projection_pose_pitch, :float},
    0x7675 => {:projection_pose_roll, :float},
    0x73A4 => {:segment_uid, :binary},
    0x3CB923 => {:previous_uid, :binary},
    0x3EB923 => {:next_uid, :binary},
    0x4444 => {:segment_families, {:repeated, :binary}},
    0x63A2 => {:codec_private, :binary},
    0x2EB524 => {:color_space, :binary},
    0x7672 => {:projection_private, :binary},
    0x4255 => {:compression_settings, :binary},
    0x47E2 => {:encryption_key_id, :binary},
    0x53AB => {:seek_id, :binary},
    0x4485 => {:tag_binary, :binary},
    0x6E67 => {:chapter_segment_uid, :binary},
    0x41ED => {:block_add_id_extra_data, :binary},
    0x66A5 => {:translate_id, :binary},
    0xE0 => {:video, :master},
    0xE1 => {:audio, :master},
    0x55B0 => {:colour, :master},
    0x55D0 => {:mastering_metadata, :master},
    0x7670 => {:projection, :master},
    0x6D80 => {:content_encodings, :master},
    0x5034 => {:compression, :master},
    0x5035 => {:encryption, :master},
    0x47E7 => {:aes_settings, :master},
    0x63C0 => {:targets, :master},
    0xE2 => {:track_operation, :master},
    0xE3 => {:track_combine_planes, :master},
    0xE9 => {:track_join_blocks, :master},
    0x6240 => {:content_encoding, :repeated},
    0x67C8 => {:simple_tags, :repeated},
    0xB6 => {:chapter_atoms, :repeated},
    0x80 => {:chapter_displays, :repeated},
    0xB7 => {:track_positions, :repeated},
    0xDB => {:cue_references, :repeated},
    0x6924 => {:chapter_translations, :repeated},
    0x6624 => {:track_translations, :repeated},
    0x41E4 => {:block_addition_mappings, :repeated},
    0xE4 => {:track_planes, :repeated},
    0x8F => {:chapter_tracks, :repeated},
    0x465C => {:attachment_data, :size},
    0x4461 => {:date_utc, :date},
    0x69A5 => {:chapter_translate_id, :binary},
    0x69BF => {:chapter_translate_codec, :uint},
    0x69FC => {:chapter_translate_edition_uids, {:repeated, :uint}},
    0x89 => {:chapter_track_uids, {:repeated, :uint}},
    0xE5 => {:plane_uid, :uint},
    0xE6 => {:plane_type, :uint},
    0xED => {:join_uids, {:repeated, :uint}}
  }

  defp fields(nil), do: %{}

  defp fields(node) do
    Enum.reduce(node.children, %{}, fn child, acc ->
      case @schema[child.id] do
        {name, :repeated} -> append(acc, name, fields(child))
        {name, {:repeated, type}} -> append(acc, name, decode(type, child))
        {name, type} -> put_value(acc, name, decode(type, child))
        nil -> acc
      end
    end)
    |> Enum.into(%{}, fn {key, value} ->
      case value do
        list when is_list(list) -> {key, Enum.reverse(list)}
        _ -> {key, value}
      end
    end)
  end

  defp append(acc, _, nil), do: acc
  defp append(acc, name, value), do: Map.update(acc, name, [value], &[value | &1])

  defp put_value(acc, _, nil), do: acc
  defp put_value(acc, key, value), do: Map.put(acc, key, value)

  defp decode(:master, node), do: fields(node)
  defp decode(:size, node), do: %{size: node.size, complete: node.complete}
  defp decode(_, %{complete: false}), do: nil
  defp decode(:uint, %{data: data}) when byte_size(data) <= 8, do: :binary.decode_unsigned(data)

  defp decode(:bool, %{data: data}) when byte_size(data) <= 8,
    do: :binary.decode_unsigned(data) != 0

  defp decode(:text, %{data: data}) when byte_size(data) <= 4096 do
    if String.valid?(data), do: :binary.copy(String.trim_trailing(data, <<0>>))
  end

  defp decode(:float, %{data: <<value::float-32>>}), do: value
  defp decode(:float, %{data: <<value::float-64>>}), do: value
  defp decode(:float, %{data: <<>>}), do: 0.0

  defp decode(:binary, %{data: data}) do
    %{
      size: byte_size(data),
      prefix: :binary.copy(binary_part(data, 0, min(4096, byte_size(data))))
    }
  end

  defp decode(:date, %{data: <<ns::signed-64>>}) do
    %{nanoseconds_since_2001: ns, utc: date(ns)}
  end

  defp decode(_, _), do: nil

  defp date(ns) do
    case DateTime.from_unix(ns + 978_307_200_000_000_000, :nanosecond) do
      {:ok, date} -> date
      _ -> nil
    end
  end
end
