defmodule FormatParser.Audio.MIDITrack do
  @moduledoc """
  Bounded SMF track scanning: delta quantities, running status, meta and system
  exclusive envelopes, untimed channel/message summaries and tempo maps.
  Performance events are counted rather than retained as note sequences.
  """
  import Bitwise
  alias FormatParser.Audio.MIDIMeta

  @doc "Reads track metadata while charging a shared file-wide traversal and retention budget."
  @spec parse(binary(), non_neg_integer(), map()) :: {map(), map()}
  def parse(data, offset, budget) do
    initial = %{
      offset: offset,
      ticks: 0,
      running: nil,
      count: 0,
      channels: %{},
      meta: [],
      tempos: [],
      sysex: [],
      warnings: MapSet.new(),
      tempo_complete: true,
      end_of_track: false
    }

    {state, budget, trailing} = scan(data, initial, budget)
    {finish(state, trailing), budget}
  end

  defp finish(state, trailing) do
    channels =
      state.channels
      |> Enum.sort()
      |> Enum.map(fn {channel, info} ->
        Map.merge(info, %{
          channel: channel,
          programs: Enum.sort(info.programs),
          controllers: Enum.sort(info.controllers),
          bank_select_msb: Enum.sort(info.bank_select_msb),
          bank_select_lsb: Enum.sort(info.bank_select_lsb)
        })
      end)

    %{
      event_count: state.count,
      duration_ticks: if(state.end_of_track, do: state.ticks),
      observed_ticks: state.ticks,
      end_of_track: state.end_of_track,
      complete: state.end_of_track and trailing == 0,
      trailing_bytes: trailing,
      channels: channels,
      meta_events: Enum.reverse(state.meta),
      tempo_events: Enum.reverse(state.tempos),
      tempo_complete: state.tempo_complete,
      sysex_events: Enum.reverse(state.sysex),
      warnings: state.warnings |> Enum.sort(),
      stop_offset: state.offset
    }
  end

  defp scan(<<>>, state, budget), do: {warn(state, :missing_end_of_track), budget, 0}

  defp scan(data, state, %{events: 0} = budget),
    do: {warn(state, :event_limit), budget, byte_size(data)}

  defp scan(data, state, budget) do
    with {:ok, delta, body} <- vlq(data),
         {:ok, event, rest, running} <- event(body, state.running) do
      event =
        Map.merge(event, %{
          ticks: state.ticks + delta,
          offset: state.offset + byte_size(data) - byte_size(body)
        })

      state = %{
        state
        | ticks: state.ticks + delta,
          offset: state.offset + byte_size(data) - byte_size(rest),
          running: running,
          count: state.count + 1
      }

      {next, budget} = process(event, state, %{budget | events: budget.events - 1})
      advance(event, rest, next, budget)
    else
      {:error, reason} -> {warn(state, reason), budget, byte_size(data)}
    end
  end

  defp advance(%{kind: :meta, type: 0x2F}, rest, state, budget) do
    state = if rest == <<>>, do: state, else: warn(state, :trailing_after_end_of_track)
    {state, budget, byte_size(rest)}
  end

  defp advance(_, rest, state, budget), do: scan(rest, state, budget)

  defp vlq(data), do: vlq(data, 0, 4)

  defp vlq(<<byte, rest::binary>>, value, n) when byte < 128 and n > 0,
    do: {:ok, (value <<< 7) + byte, rest}

  defp vlq(<<byte, rest::binary>>, value, n) when n > 1,
    do: vlq(rest, (value <<< 7) + band(byte, 127), n - 1)

  defp vlq(<<>>, _, _), do: {:error, :truncated_vlq}
  defp vlq(_, _, _), do: {:error, :invalid_vlq}

  defp event(<<0xFF, type, rest::binary>>, _) do
    payload(rest, %{kind: :meta, type: type})
  end

  defp event(<<status, rest::binary>>, _) when status in [0xF0, 0xF7],
    do: payload(rest, %{kind: :sysex, status: status})

  defp event(<<status, rest::binary>>, _) when status in 0x80..0xEF, do: channel(status, rest)

  defp event(<<byte, _::binary>> = data, status) when byte < 128 and status in 0x80..0xEF,
    do: channel(status, data)

  defp event(<<byte, _::binary>>, _) when byte < 128, do: {:error, :missing_running_status}
  defp event(<<>>, _), do: {:error, :truncated_event}
  defp event(_, _), do: {:error, :invalid_status}

  defp payload(data, event) do
    with {:ok, size, rest} <- vlq(data), true <- size <= byte_size(rest) do
      <<value::binary-size(size), tail::binary>> = rest
      {:ok, Map.put(event, :payload, value), tail, nil}
    else
      false -> {:error, :truncated_event_payload}
      {:error, _} = error -> error
    end
  end

  defp channel(status, data) do
    command = status >>> 4

    case {command, data} do
      {n, <<a, rest::binary>>} when n in [12, 13] and a < 128 ->
        {:ok, %{kind: :channel, channel: band(status, 15), command: command, a: a, b: nil}, rest,
         status}

      {n, <<a, b, rest::binary>>} when n not in [12, 13] and a < 128 and b < 128 ->
        {:ok, %{kind: :channel, channel: band(status, 15), command: command, a: a, b: b}, rest,
         status}

      _ ->
        {:error, :invalid_channel_event_data}
    end
  end

  defp process(%{kind: :channel} = event, state, budget) do
    old =
      Map.get(state.channels, event.channel, %{
        message_counts: %{},
        programs: MapSet.new(),
        controllers: MapSet.new(),
        bank_select_msb: MapSet.new(),
        bank_select_lsb: MapSet.new(),
        note_on_count: 0,
        note_off_count: 0
      })

    updated =
      Map.update!(
        old,
        :message_counts,
        &Map.update(&1, command_name(event.command), 1, fn n -> n + 1 end)
      )

    updated = channel_summary(updated, event) |> bank_summary(event)
    {%{state | channels: Map.put(state.channels, event.channel, updated)}, budget}
  end

  defp process(%{kind: :meta} = event, state, budget) do
    {state, budget} = tempo(event, state, budget)
    state = end_event(event, state)
    retain(event, state, budget, :meta)
  end

  defp process(event, state, budget), do: retain(event, state, budget, :sysex)

  defp command_name(8), do: :note_off
  defp command_name(9), do: :note_on
  defp command_name(10), do: :polyphonic_pressure
  defp command_name(11), do: :control_change
  defp command_name(12), do: :program_change
  defp command_name(13), do: :channel_pressure
  defp command_name(14), do: :pitch_bend

  defp channel_summary(info, %{command: 9, b: velocity}) when velocity > 0,
    do: Map.update!(info, :note_on_count, &(&1 + 1))

  defp channel_summary(info, %{command: 9, b: 0}),
    do: Map.update!(info, :note_off_count, &(&1 + 1))

  defp channel_summary(info, %{command: 8}), do: Map.update!(info, :note_off_count, &(&1 + 1))

  defp channel_summary(info, %{command: 12, a: program}),
    do: Map.update!(info, :programs, &MapSet.put(&1, program))

  defp channel_summary(info, %{command: 11, a: controller}),
    do: Map.update!(info, :controllers, &MapSet.put(&1, controller))

  defp channel_summary(info, _), do: info

  defp bank_summary(info, %{command: 11, a: 0, b: value}),
    do: Map.update!(info, :bank_select_msb, &MapSet.put(&1, value))

  defp bank_summary(info, %{command: 11, a: 32, b: value}),
    do: Map.update!(info, :bank_select_lsb, &MapSet.put(&1, value))

  defp bank_summary(info, _), do: info

  defp tempo(%{type: 0x51, payload: <<value::24>>, ticks: ticks}, state, %{tempos: left} = budget)
       when value > 0 and left > 0 do
    entry = %{ticks: ticks, microseconds_per_quarter_note: value, bpm: 60_000_000 / value}
    {%{state | tempos: [entry | state.tempos]}, %{budget | tempos: left - 1}}
  end

  defp tempo(%{type: 0x51, payload: <<value::24>>}, state, budget) when value > 0,
    do: {%{warn(state, :tempo_limit) | tempo_complete: false}, budget}

  defp tempo(%{type: 0x51}, state, budget),
    do: {%{warn(state, :invalid_tempo) | tempo_complete: false}, budget}

  defp tempo(_, state, budget), do: {state, budget}

  defp end_event(%{type: 0x2F, payload: <<>>}, state), do: %{state | end_of_track: true}
  defp end_event(%{type: 0x2F}, state), do: warn(state, :invalid_end_of_track)
  defp end_event(_, state), do: state

  defp retain(_, state, %{entries: 0} = budget, _),
    do: {warn(state, :metadata_event_limit), budget}

  defp retain(event, state, budget, field) do
    size = byte_size(event.payload)
    retained = min(size, min(4096, budget.bytes))
    prefix = :binary.copy(binary_part(event.payload, 0, retained))

    record =
      event
      |> Map.delete(:payload)
      |> Map.merge(%{length: size, raw: prefix, truncated: retained < size})

    record = details(record, prefix, field)
    state = if record.truncated, do: warn(state, :metadata_payload_limit), else: state
    state = if Map.get(record, :invalid), do: warn(state, :invalid_meta_event), else: state

    {Map.update!(state, field, &[record | &1]),
     %{budget | entries: budget.entries - 1, bytes: budget.bytes - retained}}
  end

  defp details(record, data, :meta) do
    decoded =
      if record.truncated and record.type not in 1..9,
        do: %{},
        else: MIDIMeta.decode(record.type, data)

    Map.merge(Map.put(record, :name, MIDIMeta.name(record.type)), decoded)
  end

  defp details(record, data, :sysex) do
    manufacturer = if record.status == 0xF0, do: MIDIMeta.manufacturer(data)
    Map.put(record, :manufacturer_id, manufacturer)
  end

  defp warn(state, warning), do: %{state | warnings: MapSet.put(state.warnings, warning)}
end
