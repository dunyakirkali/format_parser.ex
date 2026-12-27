defmodule FormatParser.Audio.Ogg do
  @moduledoc """
  Enumerates Ogg physical pages and logical streams, reassembling only
  bounded codec header packets. Audio frames are never decoded.
  """
  import Bitwise

  alias FormatParser.Audio
  alias FormatParser.Audio.{OggHeaders, OggPages}

  @max_pages 131_072
  @max_directory 4096
  @max_streams 64
  @max_packet 16 * 1024 * 1024 + 8
  @max_header_bytes 32 * 1024 * 1024

  @doc "Parses recognized Ogg audio streams and their container metadata."
  @spec parse(binary()) :: Audio.t() | {:error, binary()}
  def parse(<<"OggS", _::binary>> = file) do
    state =
      scan(file, %{
        offset: 0,
        pages: [],
        count: 0,
        streams: %{},
        order: [],
        budget: @max_header_bytes,
        warnings: []
      })

    streams =
      state.order
      |> Enum.reverse()
      |> Enum.map(&public_stream(Map.fetch!(state.streams, &1)))

    case Enum.find(streams, &(&1.format != nil)) do
      nil -> {:error, file}
      primary -> result(primary, streams, state, byte_size(file))
    end
  end

  def parse(file), do: {:error, file}

  defp result(primary, streams, state, file_size) do
    container = %{
      page_count: state.count,
      pages: Enum.reverse(state.pages),
      page_directory_complete: state.count <= @max_directory,
      stream_count: length(streams),
      primary_serial: primary.serial,
      streams: streams,
      parsed_bytes: state.offset,
      file_size: file_size,
      complete: state.offset == file_size and Enum.all?(streams, & &1.complete),
      warnings: Enum.reverse(state.warnings)
    }

    %Audio{
      format: primary.format,
      sample_rate_hz: primary.sample_rate_hz,
      num_audio_channels: primary.channels,
      intrinsics:
        Map.merge(primary.metadata, %{
          ogg: container,
          duration_seconds: primary.duration_seconds,
          duration_source: primary.duration_source
        })
    }
  end

  defp scan(<<>>, state), do: state
  defp scan(_, %{count: @max_pages} = state), do: warn(state, :ogg_page_limit)

  defp scan(data, state) do
    case OggPages.read(data, state.offset) do
      {:ok, page, body, rest} ->
        if Map.has_key?(state.streams, page.serial) or map_size(state.streams) < @max_streams do
          scan(rest, add_page(state, page, body))
        else
          warn(state, :ogg_stream_limit)
        end

      {:error, issue} ->
        warn(state, issue)
    end
  end

  defp warn(state, issue), do: %{state | warnings: [{issue, state.offset} | state.warnings]}

  defp new_stream(page) do
    %{
      serial: page.serial,
      first_page_offset: page.offset,
      last_page_offset: page.offset,
      first_sequence: page.sequence,
      last_sequence: nil,
      first_checksum: page.checksum,
      last_checksum: page.checksum,
      first_granule: nil,
      last_granule: nil,
      eos_granule: nil,
      page_count: 0,
      packet_count: 0,
      payload_bytes: 0,
      page_bytes: 0,
      bos: page.bos,
      eos: false,
      pending: false,
      drop: false,
      fragments: [],
      fragment_size: 0,
      packet_start: nil,
      headers: OggHeaders.new(),
      header_packets: [],
      warnings: MapSet.new(),
      opus_prefix: <<>>,
      opus_samples: 0,
      opus_packets: 0,
      opus_invalid: false,
      initial_position_checked: false,
      initial_offset: nil
    }
  end

  defp add_page(state, page, body) do
    {stream, order} =
      case Map.fetch(state.streams, page.serial) do
        {:ok, stream} -> {stream, state.order}
        :error -> {new_stream(page), [page.serial | state.order]}
      end

    stream = reconcile(stream, page)

    {stream, budget} =
      segments(:binary.bin_to_list(page.lacing), body, stream, page.offset, state.budget)

    stream = update_page_stats(stream, page)
    pages = if state.count < @max_directory, do: [page | state.pages], else: state.pages

    %{
      state
      | offset: page.offset + page.size,
        count: state.count + 1,
        pages: pages,
        order: order,
        budget: budget,
        streams: Map.put(state.streams, page.serial, stream)
    }
  end

  defp reconcile(stream, page) do
    gap =
      stream.last_sequence != nil and page.sequence != band(stream.last_sequence + 1, 0xFFFFFFFF)

    mismatch = page.continued != stream.pending

    stream =
      stream
      |> issue(gap, :page_sequence_gap)
      |> issue(mismatch, :packet_continuation_mismatch)
      |> issue(stream.eos, :page_after_eos)
      |> issue(stream.page_count == 0 and not page.bos, :missing_bos)
      |> issue(stream.page_count > 0 and page.bos, :duplicate_bos)
      |> issue(band(page.header_type, 0xF8) != 0, :reserved_page_flags)

    if gap or mismatch do
      stream = if stream.page_count > 0 or page.continued, do: abort_headers(stream), else: stream

      %{
        stream
        | pending: page.continued,
          drop: page.continued,
          fragments: [],
          fragment_size: 0,
          packet_start: nil,
          opus_prefix: <<>>,
          opus_invalid: true
      }
    else
      stream
    end
  end

  defp abort_headers(%{headers: %{stage: :done}} = stream), do: stream

  defp abort_headers(stream) do
    headers = OggHeaders.finish(stream.headers)
    %{stream | headers: %{headers | stage: :done}}
  end

  defp segments([], _, stream, _, budget), do: {stream, budget}

  defp segments([size | sizes], body, stream, offset, budget) do
    data = binary_part(body, 0, size)
    rest = binary_part(body, size, byte_size(body) - size)
    {stream, budget} = fragment(stream, data, offset, budget)

    stream =
      if size < 255 do
        stream |> finish_packet() |> Map.put(:pending, false)
      else
        %{stream | pending: true}
      end

    segments(sizes, rest, stream, offset, budget)
  end

  defp fragment(%{drop: true} = stream, _, _, budget), do: {stream, budget}

  defp fragment(%{headers: %{stage: :done}} = stream, data, _, budget),
    do: {opus_prefix(stream, data), budget}

  defp fragment(stream, data, offset, budget) do
    size = byte_size(data)

    if size > budget or stream.fragment_size + size > @max_packet do
      stream = stream |> issue(true, :header_packet_limit) |> abort_headers()
      {%{stream | drop: true, fragments: [], fragment_size: 0}, budget}
    else
      {%{
         stream
         | fragments: [data | stream.fragments],
           fragment_size: stream.fragment_size + size,
           packet_start: stream.packet_start || offset
       }, budget - size}
    end
  end

  defp finish_packet(%{drop: true} = stream), do: reset_packet(stream)

  defp finish_packet(%{headers: %{stage: :done}} = stream) do
    stream |> opus_packet() |> reset_packet()
  end

  defp finish_packet(stream) do
    packet = stream.fragments |> Enum.reverse() |> IO.iodata_to_binary()
    headers = OggHeaders.packet(stream.headers, packet)

    record = %{
      index: stream.packet_count,
      first_page_offset: stream.packet_start,
      size: byte_size(packet)
    }

    %{stream | headers: headers, header_packets: [record | stream.header_packets]}
    |> reset_packet()
  end

  defp reset_packet(stream) do
    %{
      stream
      | packet_count: stream.packet_count + 1,
        drop: false,
        fragments: [],
        fragment_size: 0,
        packet_start: nil,
        opus_prefix: <<>>
    }
  end

  defp opus_prefix(%{headers: %{format: :opus}, initial_position_checked: false} = stream, data) do
    needed = 2 - byte_size(stream.opus_prefix)
    prefix = binary_part(data, 0, min(needed, byte_size(data)))
    %{stream | opus_prefix: stream.opus_prefix <> prefix}
  end

  defp opus_prefix(stream, _), do: stream

  defp opus_packet(%{headers: %{format: :opus}, initial_position_checked: false} = stream) do
    samples = opus_samples(stream.opus_prefix)

    %{
      stream
      | opus_samples: stream.opus_samples + (samples || 0),
        opus_packets: stream.opus_packets + 1,
        opus_invalid: stream.opus_invalid or is_nil(samples)
    }
  end

  defp opus_packet(stream), do: stream

  defp opus_samples(<<toc, rest::binary>>) do
    configuration = toc >>> 3

    frame_samples =
      cond do
        configuration < 12 -> Enum.at([480, 960, 1920, 2880], rem(configuration, 4))
        configuration < 16 -> Enum.at([480, 960], rem(configuration, 2))
        true -> Enum.at([120, 240, 480, 960], rem(configuration, 4))
      end

    total = opus_frame_count(band(toc, 3), rest) * frame_samples
    if total in 1..5760, do: total
  end

  defp opus_samples(_), do: nil

  defp opus_frame_count(0, _), do: 1
  defp opus_frame_count(code, _) when code in [1, 2], do: 2
  defp opus_frame_count(3, <<count, _::binary>>), do: band(count, 63)
  defp opus_frame_count(_, _), do: 0

  defp update_page_stats(stream, page) do
    stream = maybe_initial_position(stream, page)

    %{
      stream
      | last_page_offset: page.offset,
        last_sequence: page.sequence,
        last_checksum: page.checksum,
        first_granule: stream.first_granule || page.granule_position,
        last_granule: page.granule_position || stream.last_granule,
        eos_granule: if(page.eos, do: page.granule_position, else: stream.eos_granule),
        page_count: stream.page_count + 1,
        page_bytes: stream.page_bytes + page.size,
        payload_bytes: stream.payload_bytes + page.payload_size,
        eos: stream.eos or page.eos
    }
  end

  defp maybe_initial_position(
         %{headers: %{format: :opus}, initial_position_checked: false, opus_packets: count} =
           stream,
         %{granule_position: granule} = page
       )
       when count > 0 and is_integer(granule) do
    valid = not stream.opus_invalid and (page.eos or granule >= stream.opus_samples)
    initial = if valid, do: max(granule - stream.opus_samples, 0)

    %{stream | initial_position_checked: true, initial_offset: initial}
    |> issue(not valid, :unknown_opus_initial_position)
  end

  defp maybe_initial_position(stream, _), do: stream

  defp public_stream(stream) do
    headers = OggHeaders.finish(stream.headers)
    warnings = stream.warnings |> MapSet.to_list() |> Enum.sort()

    complete =
      stream.bos and stream.eos and not stream.pending and
        :page_sequence_gap not in warnings and :packet_continuation_mismatch not in warnings and
        :page_after_eos not in warnings and :duplicate_bos not in warnings

    {duration, source} = duration(stream, headers, complete and headers.complete)

    stats =
      Map.take(stream, [
        :serial,
        :first_page_offset,
        :last_page_offset,
        :first_sequence,
        :last_sequence,
        :first_checksum,
        :last_checksum,
        :first_granule,
        :last_granule,
        :eos_granule,
        :page_count,
        :packet_count,
        :payload_bytes,
        :page_bytes,
        :bos,
        :eos
      ])

    Map.merge(stats, %{
      format: headers.format,
      metadata: headers.metadata,
      sample_rate_hz: headers.sample_rate_hz,
      channels: headers.channels,
      header_packets: Enum.reverse(stream.header_packets),
      headers_complete: headers.complete,
      complete: complete,
      opus_initial_offset: stream.initial_offset,
      duration_seconds: duration,
      duration_source: source,
      warnings:
        warnings ++ headers.warnings ++ if(stream.pending, do: [:unfinished_packet], else: [])
    })
  end

  defp duration(_, %{format: :oggflac, metadata: %{duration_seconds: seconds}}, _)
       when is_number(seconds),
       do: {seconds, :streaminfo}

  defp duration(
         %{eos_granule: granule, initial_offset: offset},
         %{
           format: :opus,
           metadata: %{pre_skip: pre_skip, mapping_family: family, version: version}
         },
         true
       )
       when family in [0, 1, 2, 3, 255] and version <= 15 and is_integer(granule) and
              is_integer(offset) and granule >= offset + pre_skip,
       do: {(granule - offset - pre_skip) / 48_000, :opus_granule}

  defp duration(%{eos_granule: granule}, %{format: format, sample_rate_hz: rate}, true)
       when format in [:vorbis, :oggflac] and is_integer(granule) and is_integer(rate) and
              rate > 0,
       do: {granule / rate, :granule}

  defp duration(_, _, _), do: {nil, nil}

  defp issue(stream, true, warning),
    do: %{stream | warnings: MapSet.put(stream.warnings, warning)}

  defp issue(stream, false, _), do: stream
end
