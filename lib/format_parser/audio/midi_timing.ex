defmodule FormatParser.Audio.MIDITiming do
  @moduledoc """
  Standard MIDI File metrical or SMPTE time division and tempo-map duration.
  Format 2 sequences are independent; no single presentation duration is assumed.
  """

  @doc "Decodes PPQN or signed SMPTE frame-rate division, including 29.97 drop-frame."
  @spec division(non_neg_integer()) :: map() | nil
  def division(value) do
    case <<value::16>> do
      <<0::1, ticks::15>> when ticks > 0 ->
        %{kind: :metrical, ticks_per_quarter_note: ticks}

      <<code::signed-8, ticks>> when code in [-24, -25, -29, -30] and ticks > 0 ->
        {num, den} = if code == -29, do: {30_000, 1001}, else: {-code, 1}

        %{
          kind: :smpte,
          frame_code: code,
          frames_per_second: num / den,
          frame_rate: {num, den},
          drop_frame: code == -29,
          ticks_per_frame: ticks
        }

      _ ->
        nil
    end
  end

  @doc "Calculates track durations using the appropriate SMF tempo-map scope."
  @spec tracks([map()], non_neg_integer(), map() | nil) :: [map()]
  def tracks(tracks, format, %{kind: :metrical} = division) when format in [0, 1] do
    conductor = List.first(tracks)
    Enum.map(tracks, &with_duration(&1, conductor, division))
  end

  def tracks(tracks, 2, %{kind: :metrical} = division),
    do: Enum.map(tracks, &with_duration(&1, &1, division))

  def tracks(tracks, format, %{kind: :smpte, frame_rate: {num, den}, ticks_per_frame: ticks})
      when format in 0..2 do
    Enum.map(tracks, fn track ->
      seconds = if track.complete, do: track.duration_ticks * den / (num * ticks)
      Map.put(track, :duration_seconds, seconds)
    end)
  end

  def tracks(tracks, _, _), do: Enum.map(tracks, &Map.put(&1, :duration_seconds, nil))

  defp with_duration(
         %{complete: true, duration_ticks: ticks} = track,
         %{complete: true, tempo_complete: true, tempo_events: tempos},
         %{ticks_per_quarter_note: ppqn}
       ) do
    elapsed = elapsed(tempos, ticks, 0, 500_000, 0)
    Map.put(track, :duration_seconds, elapsed / (ppqn * 1_000_000))
  end

  defp with_duration(track, _, _), do: Map.put(track, :duration_seconds, nil)

  defp elapsed(
         [%{ticks: tick, microseconds_per_quarter_note: tempo} | rest],
         finish,
         last,
         current,
         total
       )
       when tick <= finish,
       do: elapsed(rest, finish, tick, tempo, total + (tick - last) * current)

  defp elapsed(_, finish, last, current, total), do: total + (finish - last) * current

  @doc "Returns duration for complete format 0/1 files; format 2 has no shared timeline."
  @spec duration([map()], non_neg_integer(), boolean()) :: float() | nil
  def duration(tracks, format, true) when format in [0, 1] and tracks != [] do
    durations = Enum.map(tracks, & &1.duration_seconds)
    if Enum.all?(durations, &is_number/1), do: Enum.max(durations)
  end

  def duration(_, _, _), do: nil
end
