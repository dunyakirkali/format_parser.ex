defmodule FormatParser.Audio.OggHeaders do
  @moduledoc """
  Parses Vorbis, Opus and mapped FLAC identification and metadata packets.
  All codec-specific data is derived from bounded complete packets.
  """
  import Bitwise
  alias FormatParser.Audio.{FLAC, FLACMetadata}

  @max_flac_headers 1024
  @max_flac_bytes 16 * 1024 * 1024 + 8
  @comment_limit 4096

  @doc "Initial codec-header state for an Ogg logical stream."
  @spec new() :: map()
  def new do
    %{
      format: nil,
      stage: :identification,
      complete: false,
      metadata: %{},
      sample_rate_hz: nil,
      channels: nil,
      warnings: [],
      flac_parts: [],
      flac_size: 0,
      flac_count: 0
    }
  end

  @doc "Consumes a complete header packet; audio packets are not parsed here."
  @spec packet(map(), binary()) :: map()
  def packet(%{stage: :identification} = state, <<1, "vorbis", data::binary>>),
    do: vorbis_id(state, data)

  def packet(%{stage: :identification} = state, <<"OpusHead", data::binary>>),
    do: opus_id(state, data)

  def packet(%{stage: :identification} = state, <<0x7F, "FLAC", data::binary>>),
    do: flac_id(state, data)

  def packet(%{stage: :identification} = state, <<"fLaC", data::binary>>) do
    state
    |> Map.merge(%{format: :oggflac, stage: :flac_metadata, metadata: %{mapping: :legacy}})
    |> flac_block(data)
  end

  def packet(%{stage: :identification} = state, _),
    do: %{state | stage: :done}

  def packet(%{stage: :vorbis_comment} = state, <<3, "vorbis", data::binary>>) do
    state |> comment(data, :vorbis) |> Map.put(:stage, :vorbis_setup)
  end

  def packet(%{stage: :vorbis_setup} = state, <<5, "vorbis", _::binary>> = data) do
    %{
      state
      | stage: :done,
        complete: true,
        metadata: Map.put(state.metadata, :setup_packet_size, byte_size(data))
    }
  end

  def packet(%{stage: :opus_comment} = state, <<"OpusTags", data::binary>>) do
    state |> comment(data, :opus) |> Map.merge(%{stage: :done, complete: true})
  end

  def packet(%{stage: :flac_metadata} = state, data), do: flac_block(state, data)
  def packet(%{stage: :done} = state, _), do: state

  def packet(state, _),
    do: %{state | stage: :done, warnings: [:missing_codec_header | state.warnings]}

  @doc "Finishes pending FLAC metadata and reports incomplete codec headers."
  @spec finish(map()) :: map()
  def finish(%{stage: :done} = state), do: state
  def finish(%{format: :oggflac} = state), do: finalize_flac(state, false)
  def finish(state), do: %{state | warnings: [:incomplete_codec_headers | state.warnings]}

  defp vorbis_id(
         state,
         <<version::little-32, channels, rate::little-32, max::little-signed-32,
           nominal::little-signed-32, min::little-signed-32, large::4, small::4, framing,
           _::binary>>
       ) do
    warnings =
      []
      |> flag(version != 0, :unsupported_vorbis_version)
      |> flag(channels == 0 or rate == 0, :invalid_vorbis_stream)
      |> flag(
        small not in 6..13 or large not in 6..13 or small > large,
        :invalid_vorbis_block_size
      )
      |> flag(band(framing, 1) == 0, :invalid_vorbis_framing)

    %{
      state
      | format: :vorbis,
        stage: :vorbis_comment,
        channels: nonzero(channels),
        sample_rate_hz: nonzero(rate),
        warnings: warnings,
        metadata: %{
          vorbis_version: version,
          bitrate_maximum: max,
          bitrate_nominal: nominal,
          bitrate_minimum: min,
          block_size_small: 1 <<< small,
          block_size_large: 1 <<< large,
          framing_bit: band(framing, 1) == 1
        }
    }
  end

  defp vorbis_id(state, _), do: invalid_id(state, :vorbis)

  defp opus_id(
         state,
         <<version, channels, pre_skip::little-16, rate::little-32, gain::little-signed-16,
           family, rest::binary>>
       ) do
    {mapping, issues} = opus_mapping(family, channels, rest)

    warnings =
      issues
      |> flag(version > 15, :unsupported_opus_version)
      |> flag(channels == 0, :invalid_opus_channels)

    %{
      state
      | format: :opus,
        stage: :opus_comment,
        channels: nonzero(channels),
        sample_rate_hz: 48_000,
        warnings: warnings,
        metadata:
          Map.merge(mapping, %{
            version: version,
            pre_skip: pre_skip,
            input_sample_rate_hz: nonzero(rate),
            output_gain: gain,
            output_gain_db: gain / 256,
            mapping_family: family
          })
    }
  end

  defp opus_id(state, _), do: invalid_id(state, :opus)

  defp opus_mapping(0, channels, rest) when channels in 1..2 do
    {%{
       stream_count: 1,
       coupled_count: channels - 1,
       channel_mapping: Enum.to_list(0..(channels - 1)),
       mapping_extension: :binary.copy(rest)
     }, []}
  end

  defp opus_mapping(0, _, _), do: {%{}, [:invalid_opus_mapping]}

  defp opus_mapping(3, channels, <<streams, coupled, rest::binary>>) do
    size = channels * (streams + coupled) * 2

    if streams > 0 and coupled <= streams and streams + coupled <= 255 and size <= byte_size(rest) and
         size <= 65_025 do
      matrix = binary_part(rest, 0, size)
      extension = binary_part(rest, size, byte_size(rest) - size)

      {%{
         stream_count: streams,
         coupled_count: coupled,
         demixing_matrix_q15: for(<<coefficient::little-signed-16 <- matrix>>, do: coefficient),
         matrix_rows: channels,
         matrix_columns: streams + coupled,
         mapping_extension: :binary.copy(extension)
       }, []}
    else
      {%{}, [:invalid_opus_demixing_matrix]}
    end
  end

  defp opus_mapping(family, channels, <<streams, coupled, rest::binary>>)
       when family in [1, 2, 255] and byte_size(rest) >= channels do
    table = :binary.bin_to_list(binary_part(rest, 0, channels))
    extension = binary_part(rest, channels, byte_size(rest) - channels)

    invalid =
      streams == 0 or coupled > streams or streams + coupled > 255 or
        Enum.any?(table, &(&1 != 255 and &1 >= streams + coupled))

    {%{
       stream_count: streams,
       coupled_count: coupled,
       channel_mapping: table,
       mapping_extension: :binary.copy(extension)
     }, if(invalid, do: [:invalid_opus_mapping], else: [])}
  end

  defp opus_mapping(family, _, _) when family in [1, 2, 3, 255],
    do: {%{}, [:truncated_opus_mapping]}

  defp opus_mapping(_, _, rest),
    do: {%{mapping_extension: :binary.copy(rest)}, [:unknown_opus_mapping_family]}

  defp invalid_id(state, format),
    do: %{state | format: format, stage: :done, warnings: [:invalid_identification_header]}

  defp comment(state, data, mode) do
    {decoded, issues, _} = FLACMetadata.parse_comments(data, mode, @comment_limit)
    metadata = if decoded, do: tag_data(decoded), else: %{}

    %{state | metadata: Map.merge(state.metadata, metadata), warnings: issues ++ state.warnings}
  end

  defp tag_data(decoded) do
    fields = Enum.filter(decoded.fields, & &1.valid)
    tags = Enum.group_by(fields, & &1.key, & &1.value)

    pictures =
      fields
      |> Enum.filter(&(&1.key == "METADATA_BLOCK_PICTURE"))
      |> Enum.take(32)
      |> Enum.map(&tag_picture(&1.value))

    %{comments: decoded, tags: tags, pictures: pictures}
  end

  defp tag_picture(value) when byte_size(value) <= 1_048_576 do
    with {:ok, bytes} <- Base.decode64(value),
         {picture, issues, _} when is_map(picture) <- FLACMetadata.parse(6, bytes, 0, 0) do
      Map.merge(picture, %{offset_space: :decoded_tag, warnings: issues})
    else
      _ -> %{warnings: [:invalid_picture_tag]}
    end
  end

  defp tag_picture(_), do: %{warnings: [:picture_tag_limit]}

  defp flac_id(state, <<major, minor, count::16, "fLaC", block::binary>>) do
    state =
      Map.merge(state, %{
        format: :oggflac,
        stage: :flac_metadata,
        metadata: %{
          mapping_major: major,
          mapping_minor: minor,
          declared_header_packets: nonzero(count)
        }
      })

    if major == 1, do: flac_block(state, block), else: invalid_id(state, :oggflac)
  end

  defp flac_id(state, _), do: invalid_id(state, :oggflac)

  defp flac_block(state, <<last::1, type::7, size::24, data::binary>> = block)
       when byte_size(data) == size do
    cond do
      state.flac_count == 0 and type != 0 ->
        finalize_flac(%{state | warnings: [:missing_flac_streaminfo | state.warnings]}, false)

      state.flac_count >= @max_flac_headers or
          state.flac_size + byte_size(block) > @max_flac_bytes ->
        finalize_flac(%{state | warnings: [:flac_header_limit | state.warnings]}, false)

      true ->
        state = %{
          state
          | flac_parts: [:binary.copy(block) | state.flac_parts],
            flac_size: state.flac_size + byte_size(block),
            flac_count: state.flac_count + 1
        }

        if last == 1, do: finalize_flac(state, true), else: state
    end
  end

  defp flac_block(state, _),
    do:
      finalize_flac(%{state | warnings: [:invalid_flac_metadata_packet | state.warnings]}, false)

  defp finalize_flac(state, complete) do
    file = IO.iodata_to_binary(["fLaC" | Enum.reverse(state.flac_parts)])
    result = FLAC.parse(file)
    meta = result.intrinsics |> Map.drop([:audio_offset, :audio_bytes, :warnings])
    declared = state.metadata[:declared_header_packets]
    warnings = state.warnings ++ result.intrinsics.warnings
    warnings = flag(warnings, not complete, :incomplete_flac_headers)

    warnings =
      flag(
        warnings,
        complete and is_integer(declared) and declared != state.flac_count - 1,
        :flac_header_count_mismatch
      )

    %{
      state
      | stage: :done,
        complete: complete and result.intrinsics.metadata_complete,
        flac_parts: [],
        sample_rate_hz: result.sample_rate_hz,
        channels: result.num_audio_channels,
        metadata:
          Map.merge(state.metadata, Map.put(meta, :metadata_offset_space, :reconstructed_flac)),
        warnings: warnings
    }
  end

  defp nonzero(0), do: nil
  defp nonzero(n), do: n
  defp flag(issues, true, issue), do: [issue | issues]
  defp flag(issues, false, _), do: issues
end
