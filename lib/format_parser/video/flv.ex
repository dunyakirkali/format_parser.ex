defmodule FormatParser.Video.FLV do
  @moduledoc """
  FLV container metadata from bounded tag headers and AMF0 script data,
  including legacy and Enhanced RTMP media configuration. Media frame
  payloads remain compressed and script data is never executed.
  """
  import Bitwise
  alias FormatParser.Video
  alias FormatParser.Video.{FLVAMF, FLVCodec}

  @tag_limit 100_000
  @inventory_limit 4096
  @script_limit 256
  @keyframe_limit 1024
  @budget 8 * 1024 * 1024

  @doc "Reads an FLV v1 document and its bounded tag metadata."
  @spec parse(binary()) :: Video.t() | {:error, binary()}
  def parse(<<"FLV", 1, flags, offset::32, _::binary>> = file) do
    header = %{
      version: 1,
      flags: flags,
      has_audio: (flags &&& 4) != 0,
      has_video: (flags &&& 1) != 0,
      data_offset: offset,
      reserved_flags: flags &&& 0xFA
    }

    {header, state} = body(file, header, initial())
    result(header, state)
  end

  def parse(<<"FLV", 1, _::binary>>),
    do: result(%{version: 1}, warn(initial(), :truncated_header, true))

  def parse(file), do: {:error, file}

  defp initial do
    %{
      count: 0,
      inventory: [],
      counts: %{},
      bytes: %{},
      tracks: %{},
      order: [],
      scripts: [],
      script_count: 0,
      metadata: %{},
      keyframes: [],
      keyframe_count: 0,
      first_timestamp_ms: nil,
      last_timestamp_ms: nil,
      maximum_timestamp_ms: nil,
      minimum_timestamp_ms: nil,
      encrypted_tag_count: 0,
      budget: @budget,
      complete: true,
      metadata_complete: true,
      warnings: [],
      warning_count: 0
    }
  end

  defp body(file, %{data_offset: offset} = header, state)
       when offset >= 9 and offset + 4 <= byte_size(file) do
    extension = binary_part(file, 9, offset - 9)
    <<_::binary-size(^offset), first::32, rest::binary>> = file
    header = Map.merge(header, %{extension: raw(extension, 256), previous_tag_size_0: first})

    state =
      if first != 0, do: warn(state, {:invalid_previous_tag_size, offset}, true), else: state

    {header, scan(rest, offset + 4, state)}
  end

  defp body(_, header, state), do: {header, warn(state, :invalid_or_truncated_data_offset, true)}

  defp scan(<<>>, _, state), do: state
  defp scan(_, offset, %{count: @tag_limit} = state), do: warn(state, {:tag_limit, offset}, true)

  defp scan(
         <<reserved::2, filter::1, type::5, size::24, low::24, high, stream::24, tail::binary>>,
         offset,
         state
       ) do
    available = min(size, byte_size(tail))
    <<payload::binary-size(^available), rest::binary>> = tail
    <<timestamp::signed-32>> = <<high, low::24>>

    tag = %{
      type_id: type,
      type: kind(type),
      reserved: reserved,
      filtered: filter == 1,
      offset: offset,
      data_offset: offset + 11,
      declared_size: size,
      available_size: available,
      timestamp_ms: timestamp,
      timestamp_raw: high * 16_777_216 + low,
      stream_id: stream,
      complete: available == size
    }

    step(tag, payload, rest, state)
  end

  defp scan(_, offset, state), do: warn(state, {:truncated_tag_header, offset}, true)

  defp step(%{complete: false} = tag, _, _, state) do
    state |> inventory(tag) |> warn({:truncated_tag, tag.offset}, true)
  end

  defp step(tag, payload, <<previous::32, rest::binary>>, state) do
    valid = previous == tag.declared_size + 11
    tag = Map.merge(tag, %{previous_tag_size: previous, previous_tag_size_valid: valid})
    state = inventory(state, tag)
    state = if valid, do: state, else: warn(state, {:invalid_previous_tag_size, tag.offset}, true)
    state = interpret(tag, payload, state)
    scan(rest, tag.offset + 15 + tag.declared_size, state)
  end

  defp step(tag, payload, _, state) do
    state
    |> inventory(tag)
    |> then(&interpret(tag, payload, &1))
    |> warn({:missing_previous_tag_size, tag.offset}, true)
  end

  defp inventory(state, tag) do
    count = state.count + 1
    entries = if count <= @inventory_limit, do: [tag | state.inventory], else: state.inventory

    %{
      state
      | count: count,
        inventory: entries,
        counts: increment(state.counts, tag.type, 1),
        bytes: increment(state.bytes, tag.type, tag.available_size),
        first_timestamp_ms: state.first_timestamp_ms || tag.timestamp_ms,
        last_timestamp_ms: tag.timestamp_ms,
        minimum_timestamp_ms: min_value(state.minimum_timestamp_ms, tag.timestamp_ms),
        maximum_timestamp_ms: max_value(state.maximum_timestamp_ms, tag.timestamp_ms)
    }
  end

  defp interpret(%{filtered: true}, _, state),
    do: %{state | encrypted_tag_count: state.encrypted_tag_count + 1, metadata_complete: false}

  defp interpret(%{type: :script} = tag, payload, state), do: script(state, tag, payload, nil)

  defp interpret(%{type: kind} = tag, payload, state) when kind in [:audio, :video] do
    %{tracks: tracks, complete: complete} = FLVCodec.read(kind, payload)
    state = if complete, do: state, else: warn(state, {:invalid_media_header, tag.offset}, false)
    state = media_inventory(state, tag, tracks)
    Enum.reduce(tracks, state, &observe(&2, tag, &1))
  end

  defp interpret(_, _, state), do: state

  defp media_inventory(
         %{inventory: [%{offset: offset} = item | rest]} = state,
         %{offset: offset},
         tracks
       ) do
    fields = [
      :kind,
      :track_id,
      :codec,
      :codec_id,
      :enhanced,
      :packet,
      :packet_type,
      :frame_type,
      :composition_time_ms,
      :command,
      :modifiers,
      :complete
    ]

    %{state | inventory: [Map.put(item, :media, Enum.map(tracks, &Map.take(&1, fields))) | rest]}
  end

  defp media_inventory(state, _, _), do: state

  defp observe(state, tag, observation) do
    key = {observation.kind, observation.track_id}
    {track, state} = track(state, key)
    track = update_track(track, observation, tag)
    {track, state} = track_configuration(track, state, observation, tag)
    state = put_in(state.tracks[key], track)

    state =
      if observation[:metadata_data],
        do: script(state, tag, observation.metadata_data, observation.track_id),
        else: state

    keyframe(state, tag, observation)
  end

  defp track(state, key) do
    case state.tracks[key] do
      nil ->
        {kind, id} = key

        {%{
           kind: kind,
           track_id: id,
           codecs: [],
           codec: nil,
           codec_id: nil,
           enhanced: false,
           counts: %{},
           configurations: [],
           configurations_complete: true,
           first_header: nil,
           last_header: nil,
           first_header_codec_id: nil,
           last_header_codec_id: nil,
           channel_configuration_codec_id: nil,
           coded_packet_count: 0,
           first_dts_ms: nil,
           last_dts_ms: nil,
           minimum_dts_ms: nil,
           maximum_dts_ms: nil,
           minimum_pts_ms: nil,
           maximum_pts_ms: nil,
           keyframe_count: 0,
           header_signaling: nil,
           channel_configuration: nil,
           timestamp_offset_ns: nil
         }, %{state | order: [key | state.order]}}

      value ->
        {value, state}
    end
  end

  defp update_track(track, obs, tag) do
    track = update_format(track, obs)
    if obs.packet == :coded and obs.complete, do: coded(track, tag, obs), else: track
  end

  defp update_format(track, obs) do
    codecs = store_codec(track.codecs, obs[:codec], obs[:codec_id])
    signaling = Map.take(obs, [:header_sample_rate_hz, :header_bits_per_sample, :header_channels])

    %{
      track
      | counts: increment(track.counts, obs.packet, 1),
        enhanced: track.enhanced or obs[:enhanced] == true,
        codec: obs[:codec] || track.codec,
        codec_id: obs[:codec_id] || track.codec_id,
        codecs: codecs,
        first_header: track.first_header || obs[:header],
        last_header: obs[:header] || track.last_header,
        first_header_codec_id: first_header_codec(track, obs),
        last_header_codec_id: last_header_codec(track, obs),
        channel_configuration_codec_id: channel_config_codec(track, obs),
        header_signaling: nonempty(signaling, track.header_signaling),
        channel_configuration: channel_config(obs, track),
        timestamp_offset_ns: nano_offset(obs) || track.timestamp_offset_ns
    }
  end

  defp first_header_codec(%{first_header: nil}, %{header: header, codec_id: id})
       when is_map(header), do: id

  defp first_header_codec(track, _), do: track.first_header_codec_id
  defp last_header_codec(_, %{header: header, codec_id: id}) when is_map(header), do: id
  defp last_header_codec(track, _), do: track.last_header_codec_id
  defp channel_config_codec(_, %{packet: :channel_config, codec_id: id}), do: id
  defp channel_config_codec(track, _), do: track.channel_configuration_codec_id

  defp nonempty(map, fallback) when map_size(map) == 0, do: fallback
  defp nonempty(map, _), do: map
  defp channel_config(%{packet: :channel_config, header: header}, _), do: header
  defp channel_config(_, track), do: track.channel_configuration

  defp store_codec(list, nil, _), do: list

  defp store_codec(list, codec, id) do
    if length(list) < 16 and not Enum.any?(list, &(&1.id == id)),
      do: list ++ [%{id: id, codec: codec}],
      else: list
  end

  defp coded(track, tag, obs) do
    dts = tag.timestamp_ms
    pts = dts + (obs[:composition_time_ms] || 0)

    %{
      track
      | coded_packet_count: track.coded_packet_count + 1,
        first_dts_ms: track.first_dts_ms || dts,
        last_dts_ms: dts,
        minimum_dts_ms: min_value(track.minimum_dts_ms, dts),
        maximum_dts_ms: max_value(track.maximum_dts_ms, dts),
        minimum_pts_ms: min_value(track.minimum_pts_ms, pts),
        maximum_pts_ms: max_value(track.maximum_pts_ms, pts),
        keyframe_count: track.keyframe_count + if(keyframe?(obs), do: 1, else: 0)
    }
  end

  defp nano_offset(obs),
    do: Enum.find_value(Enum.reverse(obs[:modifiers] || []), & &1[:timestamp_offset_ns])

  defp track_configuration(track, state, %{configuration_data: data} = obs, tag) do
    if length(track.configurations) < 16 and byte_size(data) <= min(65_536, state.budget) do
      value = if obs.packet == :sequence_start, do: FLVCodec.configuration(obs.codec, data)
      complete = configuration_complete?(obs, value)

      config = %{
        timestamp_ms: tag.timestamp_ms,
        codec: obs.codec,
        codec_id: obs.codec_id,
        kind: obs.packet,
        raw: raw(data, 4096),
        value: value,
        complete: complete
      }

      state = %{state | budget: state.budget - byte_size(data)}

      state =
        if complete,
          do: state,
          else: warn(state, {:invalid_codec_configuration, tag.offset}, false)

      {%{
         track
         | configurations: [config | track.configurations],
           configurations_complete: track.configurations_complete and complete
       }, state}
    else
      {%{track | configurations_complete: false},
       warn(state, {:configuration_limit, tag.offset}, false)}
    end
  end

  defp track_configuration(track, state, _, _), do: {track, state}

  defp configuration_complete?(%{packet: :sequence_start, codec: codec}, value)
       when codec in [:aac, :avc, :hevc, :av1, :vp8, :vp9, :opus, :flac] do
    is_map(value) and value[:complete] != false and value[:arrays_complete] != false and
      value[:initialization_complete] != false and value[:warning] == nil and
      not Map.has_key?(value, :prefix)
  end

  defp configuration_complete?(_, _), do: true

  defp keyframe(state, tag, obs) do
    if keyframe?(obs) do
      entry = %{
        track_id: obs.track_id,
        offset: tag.offset,
        timestamp_ms: tag.timestamp_ms,
        presentation_time_ms: tag.timestamp_ms + (obs[:composition_time_ms] || 0)
      }

      %{
        state
        | keyframe_count: state.keyframe_count + 1,
          keyframes:
            if(state.keyframe_count < @keyframe_limit,
              do: [entry | state.keyframes],
              else: state.keyframes
            )
      }
    else
      state
    end
  end

  defp keyframe?(%{kind: :video, packet: :coded, frame_type: frame, complete: true})
       when frame in [1, 4], do: true

  defp keyframe?(_), do: false

  defp script(state, tag, payload, track_id) do
    if state.script_count < @script_limit and byte_size(payload) <= min(1_048_576, state.budget) do
      parsed = FLVAMF.read(payload)
      {name, object} = script_name(parsed.values)

      event =
        Map.merge(parsed, %{
          name: name,
          offset: tag.offset,
          timestamp_ms: tag.timestamp_ms,
          track_id: track_id
        })

      metadata =
        if is_nil(track_id) and name in ["onMetaData", "onMetadata"],
          do: Map.merge(state.metadata, FLVAMF.properties(object)),
          else: state.metadata

      state = %{
        state
        | scripts: [event | state.scripts],
          script_count: state.script_count + 1,
          budget: state.budget - byte_size(payload),
          metadata: metadata
      }

      if parsed.complete, do: state, else: warn(state, {:incomplete_amf, tag.offset}, false)
    else
      warn(
        %{state | script_count: state.script_count + 1},
        {:script_metadata_limit, tag.offset},
        false
      )
    end
  end

  defp script_name(["@setDataFrame", name, object | _]) when is_binary(name), do: {name, object}
  defp script_name([name, object | _]) when is_binary(name), do: {name, object}
  defp script_name([name]) when is_binary(name), do: {name, nil}
  defp script_name(_), do: {nil, nil}

  defp result(header, state) do
    tracks =
      Enum.reverse(state.order) |> Enum.map(&finish_track(state.tracks[&1], state.metadata))

    primary =
      Enum.find(tracks, &(&1.kind == :video and &1.track_id == 0)) ||
        Enum.find(tracks, &(&1.kind == :video)) || %{}

    metadata = primary[:metadata] || state.metadata
    {duration, source} = duration(state.metadata, tracks)

    %Video{
      format: :flv,
      width_px: dimension(primary[:geometry][:width_px]) || dimension(metadata["width"]),
      height_px: dimension(primary[:geometry][:height_px]) || dimension(metadata["height"]),
      intrinsics: %{
        header: header,
        metadata: state.metadata,
        scripts: Enum.reverse(state.scripts),
        script_count: state.script_count,
        tracks: tracks,
        primary_video_track: primary[:track_id],
        duration_seconds: duration,
        duration_source: source,
        tag_count: state.count,
        tag_counts: state.counts,
        tag_payload_bytes: state.bytes,
        tags: Enum.reverse(state.inventory),
        tag_inventory_complete: state.count <= @inventory_limit,
        first_timestamp_ms: state.first_timestamp_ms,
        last_timestamp_ms: state.last_timestamp_ms,
        minimum_timestamp_ms: state.minimum_timestamp_ms,
        maximum_timestamp_ms: state.maximum_timestamp_ms,
        keyframes: Enum.reverse(state.keyframes),
        observed_keyframe_count: state.keyframe_count,
        observed_keyframes_complete: state.keyframe_count <= @keyframe_limit,
        declared_keyframes: declared_keyframes(state.metadata["keyframes"]),
        encrypted_tag_count: state.encrypted_tag_count,
        complete: state.complete,
        metadata_complete: state.metadata_complete and state.complete,
        warnings: Enum.reverse(state.warnings),
        warning_count: state.warning_count
      }
    }
  end

  defp finish_track(track, metadata) do
    scoped = track_metadata(track, metadata)

    config =
      Enum.find_value(track.configurations, fn c ->
        if c.codec_id == track.codec_id, do: c.value
      end) || %{}

    track
    |> Map.merge(%{configurations: Enum.reverse(track.configurations), metadata: scoped})
    |> Map.merge(effective(track, scoped, config))
  end

  defp track_metadata(track, metadata) do
    name = if track.kind == :audio, do: "audioTrackIdInfoMap", else: "videoTrackIdInfoMap"

    scoped =
      metadata[name]
      |> FLVAMF.properties()
      |> Map.get(Integer.to_string(track.track_id))
      |> FLVAMF.properties()

    if track.track_id == 0, do: Map.merge(metadata, scoped), else: scoped
  end

  defp effective(%{kind: :audio} = track, scoped, config) do
    first = effective_header(track)

    channels =
      if track.channel_configuration_codec_id == track.codec_id,
        do: track.channel_configuration || %{},
        else: %{}

    %{
      effective_sample_rate_hz:
        preferred([
          config[:output_sample_rate_hz],
          config[:sample_rate_hz],
          first[:sample_rate_hz],
          scoped["audiosamplerate"],
          scoped["samplerate"]
        ]),
      effective_channels:
        preferred([
          channels[:channels],
          config[:output_channels],
          config[:channels],
          first[:channels],
          scoped["channels"],
          declared_channels(scoped)
        ]),
      effective_bits_per_sample:
        preferred([config[:bits_per_sample], first[:bits_per_sample], scoped["audiosamplesize"]])
    }
  end

  defp effective(track, scoped, config),
    do: %{
      geometry: config[:geometry] || effective_header(track),
      observed_frame_rate: observed_rate(track),
      declared_frame_rate: preferred([scoped["framerate"]])
    }

  defp effective_header(%{codec_id: id, last_header_codec_id: id, last_header: header})
       when is_map(header), do: header

  defp effective_header(%{codec_id: id, first_header_codec_id: id, first_header: header})
       when is_map(header), do: header

  defp effective_header(_), do: %{}

  defp preferred(values), do: Enum.find(values, &(is_number(&1) and &1 > 0))
  defp declared_channels(%{"stereo" => true}), do: 2
  defp declared_channels(%{"stereo" => false}), do: 1
  defp declared_channels(_), do: nil

  defp observed_rate(%{coded_packet_count: count, minimum_dts_ms: first, maximum_dts_ms: last})
       when count > 1 and is_integer(first) and is_integer(last) and last > first,
       do: (count - 1) * 1000 / (last - first)

  defp observed_rate(_), do: nil

  defp duration(%{"duration" => seconds}, _) when is_number(seconds) and seconds >= 0,
    do: {seconds, :on_metadata}

  defp duration(_, tracks) do
    ends = tracks |> Enum.map(& &1.maximum_pts_ms) |> Enum.filter(&is_number/1)

    if ends == [],
      do: {nil, nil},
      else: {max(0, Enum.max(ends)) / 1000, :observed_presentation_end}
  end

  defp declared_keyframes(object) do
    props = FLVAMF.properties(object)

    case {props["times"], props["filepositions"]} do
      {%{values: times, declared_count: tc}, %{values: positions, declared_count: pc}} ->
        pairs = Enum.zip(times, positions)

        records =
          pairs
          |> Enum.filter(fn {time, offset} ->
            is_number(time) and time >= 0 and is_number(offset) and offset >= 0
          end)
          |> Enum.take(@keyframe_limit)
          |> Enum.map(fn {time, offset} -> %{time_seconds: time, file_position: offset} end)

        %{
          declared_time_count: tc,
          declared_position_count: pc,
          records: records,
          complete: tc == pc and tc == length(records)
        }

      _ ->
        nil
    end
  end

  defp dimension(n) when is_integer(n) and n > 0, do: n

  defp dimension(n) when is_float(n) and n > 0 and n <= 0xFFFFFFFF,
    do: if(n == trunc(n), do: trunc(n))

  defp dimension(_), do: nil

  defp kind(8), do: :audio
  defp kind(9), do: :video
  defp kind(18), do: :script
  defp kind(_), do: :unknown

  defp raw(data, limit),
    do: %{
      size: byte_size(data),
      prefix: :binary.copy(binary_part(data, 0, min(limit, byte_size(data))))
    }

  defp increment(map, key, amount), do: Map.update(map, key, amount, &(&1 + amount))
  defp min_value(nil, value), do: value
  defp min_value(current, value), do: min(current, value)
  defp max_value(nil, value), do: value
  defp max_value(current, value), do: max(current, value)

  defp warn(state, warning, structural) do
    %{
      state
      | complete: state.complete and not structural,
        metadata_complete: false,
        warning_count: state.warning_count + 1,
        warnings:
          if(state.warning_count < 128, do: [warning | state.warnings], else: state.warnings)
    }
  end
end
