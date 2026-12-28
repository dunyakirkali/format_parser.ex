defmodule FormatParser.Audio.MIDI do
  @moduledoc """
  Standard MIDI File 1.0 header, chunk, track and timing metadata. Does not
  synthesize, interpret or retain channel-event streams as musical notation.
  """
  alias FormatParser.Audio
  alias FormatParser.Audio.{MIDITiming, MIDITrack}

  @budget %{events: 1_000_000, entries: 8192, bytes: 16 * 1024 * 1024, tempos: 8192}
  @chunk_limit 4096
  @track_limit 1024

  @doc "Reads SMF format 0, 1 or 2 metadata, preserving the legacy header fields."
  @spec parse(binary()) :: Audio.t() | {:error, binary()}
  def parse(<<"MThd", size::32, rest::binary>>) when size >= 6 and size <= byte_size(rest) do
    <<header::binary-size(size), tail::binary>> = rest
    <<format::16, count::16, division::16, extension::binary>> = header
    timing = MIDITiming.division(division)
    state = %{tracks: [], chunks: [], count: 0, budget: @budget, warnings: [], complete: true}
    state = chunks(tail, 8 + size, state, @chunk_limit)
    metadata = build_metadata(format, count, division, timing, state, extension, size)
    %Audio{format: :midi, intrinsics: metadata}
  end

  def parse(<<"MThd", size::32, _::binary>>) when size < 6,
    do: %Audio{
      format: :midi,
      intrinsics: %{header_length: size, warnings: [:invalid_header_length], complete: false}
    }

  def parse(<<"MThd", _::binary>>),
    do: %Audio{format: :midi, intrinsics: %{warnings: [:truncated_header], complete: false}}

  def parse(file), do: {:error, file}

  defp build_metadata(format, count, division, timing, state, extension, size) do
    tracks = Enum.reverse(state.tracks)
    tracks = MIDITiming.tracks(tracks, format, timing)
    warnings = header_warnings(format, count, timing, state)

    complete = complete?(state, tracks, format, count, timing)
    warnings = tempo_warnings(format, tracks, warnings)

    channels =
      tracks
      |> Enum.flat_map(fn track -> Enum.map(track.channels, & &1.channel) end)
      |> Enum.uniq()
      |> Enum.sort()

    %{
      format: format,
      num_tracks: count,
      time_division: division,
      timing: timing,
      actual_track_count: state.count,
      header_length: size,
      header_extension: bounded(extension),
      chunks: Enum.reverse(state.chunks),
      tracks: tracks,
      midi_channels: channels,
      event_count: Enum.sum(Enum.map(tracks, & &1.event_count)),
      complete: complete,
      duration_seconds: MIDITiming.duration(tracks, format, complete),
      warnings: Enum.uniq(Enum.reverse(warnings))
    }
  end

  defp complete?(state, tracks, format, count, timing) do
    state.complete and count == state.count and length(tracks) == count and
      Enum.all?(tracks, & &1.complete) and format in 0..2 and timing != nil and
      (format != 0 or count == 1) and count > 0
  end

  defp tempo_warnings(1, tracks, warnings) do
    if Enum.any?(Enum.drop(tracks, 1), &(&1.tempo_events != [])),
      do: [:tempo_outside_first_track | warnings],
      else: warnings
  end

  defp tempo_warnings(_, _, warnings), do: warnings

  defp header_warnings(format, count, timing, state) do
    checks = [
      {format not in 0..2, :unknown_smf_format},
      {format == 0 and count != 1, :invalid_format_zero_track_count},
      {count == 0, :zero_declared_tracks},
      {count != state.count, :track_count_mismatch},
      {timing == nil, :invalid_time_division}
    ]

    Enum.reduce(checks, state.warnings, fn {invalid, name}, acc ->
      if invalid, do: [name | acc], else: acc
    end)
  end

  defp chunks(<<>>, _, state, _), do: state
  defp chunks(_, _, state, 0), do: incomplete(state, :chunk_limit)

  defp chunks(<<type::binary-size(4), size::32, rest::binary>>, offset, state, limit) do
    available = min(size, byte_size(rest))
    <<payload::binary-size(available), tail::binary>> = rest

    entry = %{
      type: :binary.copy(type),
      offset: offset,
      data_offset: offset + 8,
      length: size,
      available_length: available,
      complete: available == size
    }

    state = chunk(entry, payload, state)
    state = %{state | chunks: [entry | state.chunks]}

    if entry.complete,
      do: chunks(tail, offset + 8 + size, state, limit - 1),
      else: incomplete(state, :truncated_chunk)
  end

  defp chunks(_, _, state, _), do: incomplete(state, :truncated_chunk_header)

  defp chunk(%{type: "MTrk"} = entry, payload, state) when state.count < @track_limit do
    index = state.count
    {parsed, budget} = MIDITrack.parse(payload, entry.data_offset, state.budget)

    parsed =
      Map.merge(parsed, %{
        index: index,
        offset: entry.offset,
        data_offset: entry.data_offset,
        declared_length: entry.length,
        available_length: entry.available_length,
        complete: entry.complete and parsed.complete
      })

    %{state | tracks: [parsed | state.tracks], count: index + 1, budget: budget}
  end

  defp chunk(%{type: "MTrk"}, _, state),
    do: %{incomplete(state, :track_limit) | count: state.count + 1}

  defp chunk(_, _, state), do: state

  defp bounded(data),
    do: %{
      length: byte_size(data),
      raw: :binary.copy(binary_part(data, 0, min(4096, byte_size(data)))),
      truncated: byte_size(data) > 4096
    }

  defp incomplete(state, warning),
    do: %{state | complete: false, warnings: [warning | state.warnings]}
end
