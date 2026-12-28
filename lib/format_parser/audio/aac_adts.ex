defmodule FormatParser.Audio.AACADTS do
  @moduledoc """
  Reads AAC ADTS transport headers and scans complete frames without decoding audio.
  """

  alias FormatParser.Audio.AACConfig

  @max_frames 1_000_000
  @directory_limit 4096

  @doc "Reads the seven-byte fixed and variable ADTS headers."
  @spec header(binary()) :: map() | nil
  def header(
        <<0xFFF::12, id::1, 0::2, protection::1, profile::2, rate_index::4, private::1,
          channel_config::3, original::1, home::1, copyright_bit::1, copyright_start::1, size::13,
          fullness::11, blocks::2, _::binary>>
      )
      when rate_index < 13 and not (id == 1 and profile == 3) do
    # Multiple protected blocks have a position table and a header CRC.
    header_size = if protection == 1, do: 7, else: 9 + 2 * blocks

    if size > header_size and
         (protection == 1 or blocks == 0 or size >= header_size + 3 * (blocks + 1)) do
      %{
        mpeg_version: if(id == 0, do: 4, else: 2),
        layer: 0,
        profile: AACConfig.profile(profile),
        audio_object_type: profile + 1,
        sampling_frequency_index: rate_index,
        sample_rate_hz: AACConfig.rate(rate_index),
        channel_configuration: channel_config,
        channels: AACConfig.channels(channel_config),
        private: private == 1,
        original: original == 1,
        home: home == 1,
        copyright_identification_bit: copyright_bit,
        copyright_identification_start: copyright_start == 1,
        crc_present: protection == 0,
        header_size: header_size,
        frame_size: size,
        buffer_fullness: fullness,
        variable_bitrate_indicated: fullness == 0x7FF,
        raw_data_block_count: blocks + 1,
        samples_per_frame: (blocks + 1) * 1024
      }
    end
  end

  def header(_), do: nil

  @doc "Scans an ADTS region from its exact start, never searching payloads for sync words."
  @spec parse(binary(), non_neg_integer()) :: map() | nil
  def parse(data, offset) do
    case header(data) do
      nil -> truncated_legacy(data)
      first -> if corroborated?(data, first), do: scan(data, first, offset)
    end
  end

  # Preserve the original short-prefix detection contract, without claiming metadata.
  defp truncated_legacy(<<0xFF, 0xF1, _::binary>> = data) when byte_size(data) < 7 do
    %{transport: :adts, first_frame: nil, complete: false, warnings: [:truncated_adts_header]}
  end

  defp truncated_legacy(_), do: nil

  defp corroborated?(data, %{frame_size: size}) when byte_size(data) <= size, do: true

  defp corroborated?(data, %{frame_size: size}) do
    remaining = binary_part(data, size, byte_size(data) - size)
    header(remaining) != nil or short_sync?(remaining)
  end

  defp short_sync?(<<0xFFF::12, _id::1, 0::2, _::1, _::binary>> = data),
    do: byte_size(data) < 7

  defp short_sync?(_), do: false

  defp scan(data, first, offset) do
    stats =
      walk(data, offset, %{
        frame_count: 0,
        sample_count: 0,
        audio_bytes: 0,
        raw_data_block_count: 0,
        samples_by_rate: %{},
        configurations: %{},
        frame_size_counts: %{},
        buffer_fullness_counts: %{},
        crc_frame_count: 0,
        frames: [],
        program_config: nil,
        copyright_bits: <<>>,
        copyright_id: nil,
        copyright_started: false,
        complete: false,
        warnings: []
      })

    seconds =
      Enum.reduce(stats.samples_by_rate, 0.0, fn {rate, samples}, n -> n + samples / rate end)

    duration = if(stats.complete, do: seconds)
    pce = stats.program_config

    stats
    |> Map.drop([:copyright_started, :copyright_bits])
    |> Map.merge(%{
      transport: :adts,
      first_frame: List.last(stats.frames) || first,
      first_frame_offset: offset,
      frames: Enum.reverse(stats.frames),
      directory_truncated: stats.frame_count > @directory_limit,
      sample_rate_hz: first.sample_rate_hz,
      channels: first.channels || pce_channels(first, pce),
      duration_seconds: duration,
      scanned_duration_seconds: seconds,
      duration_source: if(stats.complete, do: :adts_frame_scan),
      average_bitrate_bps: if(duration && duration > 0, do: stats.audio_bytes * 8 / duration),
      variable_bitrate_indicated: Map.has_key?(stats.buffer_fullness_counts, 0x7FF),
      variable_frame_sizes: map_size(stats.frame_size_counts) > 1,
      warnings: warnings(stats)
    })
  end

  defp walk(<<>>, _, stats), do: %{stats | complete: true}

  defp walk(_, _, %{frame_count: @max_frames} = stats), do: warn(stats, :frame_limit)

  defp walk(data, offset, stats) do
    case header(data) do
      %{frame_size: size} = current when size <= byte_size(data) ->
        <<frame::binary-size(size), rest::binary>> = data
        next = accumulate(stats, current, frame, offset)
        walk(rest, offset + size, next)

      %{frame_size: _} ->
        warn(stats, {:truncated_adts_frame, offset})

      nil ->
        warn(stats, {:unexpected_adts_header, offset})
    end
  end

  defp accumulate(stats, current, frame, offset) do
    current = error_checks(current, frame)

    config =
      {current.mpeg_version, current.audio_object_type, current.sample_rate_hz,
       current.channel_configuration}

    pce = stats.program_config || program_config(current, frame)
    stats = copyright(stats, current)

    directory =
      if stats.frame_count < @directory_limit,
        do: [Map.put(current, :offset, offset) | stats.frames],
        else: stats.frames

    %{
      stats
      | frame_count: stats.frame_count + 1,
        sample_count: stats.sample_count + current.samples_per_frame,
        raw_data_block_count: stats.raw_data_block_count + current.raw_data_block_count,
        audio_bytes: stats.audio_bytes + current.frame_size,
        samples_by_rate:
          Map.update(
            stats.samples_by_rate,
            current.sample_rate_hz,
            current.samples_per_frame,
            &(&1 + current.samples_per_frame)
          ),
        configurations: count(stats.configurations, config),
        frame_size_counts: count(stats.frame_size_counts, current.frame_size),
        buffer_fullness_counts: count(stats.buffer_fullness_counts, current.buffer_fullness),
        crc_frame_count: stats.crc_frame_count + if(current.crc_present, do: 1, else: 0),
        frames: directory,
        program_config: pce
    }
  end

  defp copyright(%{copyright_id: id} = stats, _) when is_binary(id), do: stats

  defp copyright(stats, %{
         copyright_identification_start: start,
         copyright_identification_bit: bit
       }) do
    bits =
      cond do
        start -> <<bit::1>>
        stats.copyright_started -> <<stats.copyright_bits::bitstring, bit::1>>
        true -> <<>>
      end

    case bits do
      <<id::binary-size(9)>> ->
        %{stats | copyright_id: id, copyright_bits: <<>>, copyright_started: false}

      _ ->
        %{stats | copyright_bits: bits, copyright_started: start or stats.copyright_started}
    end
  end

  defp error_checks(%{crc_present: true, raw_data_block_count: n} = header, frame) do
    position_bytes = 2 * (n - 1)
    <<_::binary-size(7), positions::binary-size(position_bytes), crc::16, _::binary>> = frame

    Map.merge(header, %{
      raw_data_block_positions: for(<<position::16 <- positions>>, do: position),
      header_crc: crc
    })
  end

  defp error_checks(header, _), do: header

  defp program_config(%{channel_configuration: 0, header_size: offset}, frame) do
    case frame do
      <<_::binary-size(offset), 5::3, rest::bitstring>> ->
        case AACConfig.pce(rest) do
          {pce, _} -> pce
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp program_config(_, _), do: nil

  defp pce_channels(%{sample_rate_hz: rate, audio_object_type: type}, %{
         sample_rate_hz: rate,
         audio_object_type: type,
         channels: count
       }) do
    count
  end

  defp pce_channels(_, _), do: nil

  defp count(map, key), do: Map.update(map, key, 1, &(&1 + 1))
  defp warn(stats, warning), do: %{stats | warnings: [warning | stats.warnings]}

  defp warnings(stats) do
    warnings = stats.warnings
    if map_size(stats.configurations) > 1, do: [:configuration_changes | warnings], else: warnings
  end
end
