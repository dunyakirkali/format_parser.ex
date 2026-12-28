defmodule FormatParser.MIDITest do
  use ExUnit.Case, async: true
  alias FormatParser.Audio
  alias FormatParser.Audio.MIDI

  test "existing silent MIDI fixture has complete zero duration and preserves header" do
    assert %Audio{format: :midi, sample_rate_hz: nil, num_audio_channels: nil, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test.mid"))

    assert %{
             format: 1,
             num_tracks: 1,
             time_division: 480,
             complete: true,
             duration_seconds: 0.0,
             event_count: 1
           } = m

    assert [%{type: "MTrk", length: 4, offset: 14, data_offset: 22}] = m.chunks
    assert [%{duration_ticks: 0, meta_events: [%{name: :end_of_track, offset: 23}]}] = m.tracks
  end

  test "format zero tempo changes, chunk inventory and extended header" do
    events =
      event(0, meta(0x51, <<500_000::24>>)) <>
        event(480, meta(0x51, <<1_000_000::24>>)) <> eot(480)

    file = header(0, 1, 480, <<1, 2>>) <> chunk("JUNK", <<1, 2, 3>>) <> track(events)
    assert %Audio{intrinsics: m} = FormatParser.parse(file)

    assert %{complete: true, duration_seconds: 1.5, header_extension: %{raw: <<1, 2>>, length: 2}} =
             m

    assert [%{type: "JUNK", length: 3}, %{type: "MTrk", complete: true}] = m.chunks

    assert [
             %{
               duration_ticks: 960,
               tempo_events: [%{ticks: 0, bpm: 120.0}, %{ticks: 480, bpm: 60.0}]
             }
           ] = m.tracks
  end

  test "format one shares the first track tempo map and longest track defines the duration" do
    conductor = event(0, meta(0x51, <<1_000_000::24>>)) <> eot(480)
    other = event(480, meta(0x51, <<250_000::24>>)) <> eot(480)
    parsed = FormatParser.parse(header(1, 2, 480) <> track(conductor) <> track(other))

    assert %{duration_seconds: 2.0, complete: true, warnings: [:tempo_outside_first_track]} =
             m = parsed.intrinsics

    assert Enum.map(m.tracks, & &1.duration_seconds) == [1.0, 2.0]
  end

  test "format two has independent sequence timing, not a shared presentation" do
    first = event(0, meta(0x51, <<500_000::24>>)) <> eot(480)
    second = event(0, meta(0x51, <<1_000_000::24>>)) <> eot(480)

    assert %Audio{intrinsics: %{duration_seconds: nil, complete: true, tracks: tracks}} =
             FormatParser.parse(header(2, 2, 480) <> track(first) <> track(second))

    assert Enum.map(tracks, & &1.duration_seconds) == [0.5, 1.0]
  end

  test "SMPTE signed frame codes and drop-frame timing ignore tempo for elapsed time" do
    for {code, ticks, expected} <- [
          {-24, 240, 1.0},
          {-25, 250, 1.0},
          {-29, 300, 1.001},
          {-30, 300, 1.0}
        ] do
      <<division::16>> = <<code::signed-8, 10>>

      file =
        header(0, 1, division) <> track(event(0, meta(0x51, <<2_000_000::24>>)) <> eot(ticks))

      assert %Audio{
               intrinsics: %{
                 timing: %{frame_code: ^code, kind: :smpte},
                 duration_seconds: duration
               }
             } = FormatParser.parse(file)

      assert_in_delta duration, expected, 0.000001
    end
  end

  test "interpret every standard meta-event family and preserve opaque binary text" do
    events =
      for {type, payload} <- [
            {0, <<17::16>>},
            {1, <<255, 1>>},
            {2, "Copyright test"},
            {3, "Silent track"},
            {4, "Test instrument"},
            {5, "la"},
            {6, "Marker"},
            {7, "Cue"},
            {8, "Program"},
            {9, "Device"},
            {0x20, <<3>>},
            {0x21, <<2>>},
            {0x51, <<500_000::24>>},
            {0x54, <<0x40, 2, 3, 4, 5>>},
            {0x58, <<6, 3, 36, 8>>},
            {0x59, <<-3::signed-8, 1>>},
            {0x7F, <<0, 1, 2, 3>>},
            {0x44, <<12>>}
          ],
          into: <<>>,
          do: event(0, meta(type, payload))

    long = :binary.copy(<<"x">>, 130)
    file = header(0, 1, 480) <> track(events <> event(128, meta(1, long)) <> eot(0))
    assert [%{meta_events: metadata}] = FormatParser.parse(file).intrinsics.tracks
    by_type = Map.new(metadata, &{&1.type, &1})
    assert %{sequence_number: 17} = by_type[0]
    assert %{text: <<255, 1>>, name: :text} = hd(tl(metadata))
    assert %{text: "Silent track", name: :track_name} = by_type[3]
    assert %{channel: 3} = by_type[0x20]
    assert %{port: 2} = by_type[0x21]
    assert %{drop_frame: true, minute: 2, fractional_frame: 5} = by_type[0x54]
    assert %{numerator: 6, denominator: 8, clocks_per_metronome_click: 36} = by_type[0x58]
    assert %{sharps_flats: -3, mode: :minor} = by_type[0x59]
    assert %{manufacturer_id: <<0, 1, 2>>} = by_type[0x7F]
    assert %{name: :unknown, raw: <<12>>} = by_type[0x44]
    assert %{length: 130, text: ^long, ticks: 128} = by_type[1]
  end

  test "channel message counts respect running status, bank selection and zero velocity" do
    # Isolated test events; no melody or timed channel-event stream is returned.
    data =
      event(0, <<0xB3, 0, 4>>) <>
        event(0, <<32, 7>>) <>
        event(0, <<0xC3, 12>>) <>
        event(0, <<13>>) <>
        event(0, <<0x93, 60, 1>>) <>
        event(2, <<60, 0>>) <>
        event(0, <<0x83, 60, 0>>) <>
        event(0, <<0xA3, 60, 1>>) <> event(0, <<0xD3, 2>>) <> event(0, <<0xE3, 0, 64>>) <> eot(0)

    assert %{midi_channels: [3], tracks: [%{channels: [info], event_count: 11}]} =
             FormatParser.parse(header(0, 1, 480) <> track(data)).intrinsics

    assert %{
             channel: 3,
             programs: [12, 13],
             controllers: [0, 32],
             bank_select_msb: [4],
             bank_select_lsb: [7],
             note_on_count: 1,
             note_off_count: 2
           } = info

    assert info.message_counts == %{
             control_change: 2,
             program_change: 2,
             note_on: 2,
             note_off: 1,
             polyphonic_pressure: 1,
             channel_pressure: 1,
             pitch_bend: 1
           }
  end

  test "SysEx envelopes and meta events cancel running status" do
    data = event(0, <<0xF0, 3, 0x7D, 0x01, 0xF7>>) <> event(0, <<0xF7, 2, 0x01, 0x02>>) <> eot(0)

    assert [
             %{
               sysex_events: [
                 %{status: 0xF0, manufacturer_id: <<0x7D>>},
                 %{status: 0xF7, manufacturer_id: nil}
               ]
             }
           ] =
             FormatParser.parse(header(0, 1, 480) <> track(data)).intrinsics.tracks

    for separator <- [meta(1, "x"), <<0xF0, 1, 0xF7>>, <<0xF7, 0>>] do
      invalid = event(0, <<0xC0, 1>>) <> event(0, separator) <> event(0, <<2>>) <> eot(0)

      assert %{
               duration_seconds: nil,
               complete: false,
               tracks: [%{warnings: [:missing_running_status]}]
             } =
               FormatParser.parse(header(0, 1, 480) <> track(invalid)).intrinsics
    end
  end

  test "malformed headers, track counts, end markers, VLQs and data do not fabricate duration" do
    assert %Audio{format: :midi, intrinsics: %{warnings: [:truncated_header]}} =
             MIDI.parse("MThd")

    assert %Audio{format: :midi, intrinsics: %{warnings: [:invalid_header_length]}} =
             MIDI.parse(<<"MThd", 0::32>>)

    assert %{duration_seconds: nil, warnings: [:track_count_mismatch]} =
             FormatParser.parse(header(1, 2, 480) <> track(eot(0))).intrinsics

    assert %{duration_seconds: nil, warnings: [:invalid_time_division]} =
             FormatParser.parse(header(0, 1, 0) <> track(eot(0))).intrinsics

    for {payload, warning} <- [
          {<<0x81, 0x81, 0x81, 0x81, 0>>, :invalid_vlq},
          {<<0, 0x90, 0xFF, 1>>, :invalid_channel_event_data},
          {<<0, 0xFF, 1, 10, 1>>, :truncated_event_payload},
          {event(0, meta(1, "x")), :missing_end_of_track},
          {eot(0) <> <<0>>, :trailing_after_end_of_track}
        ] do
      assert %{duration_seconds: nil, complete: false, tracks: [%{warnings: warnings}]} =
               FormatParser.parse(header(0, 1, 480) <> track(payload)).intrinsics

      assert warning in warnings
    end

    assert %{duration_seconds: nil, tracks: [%{tempo_complete: false, warnings: warnings}]} =
             FormatParser.parse(
               header(0, 1, 480) <> track(event(0, meta(0x51, <<0::24>>)) <> eot(480))
             ).intrinsics

    assert :invalid_tempo in warnings
  end

  test "all prefixes, oversized lengths and bounded metadata retention are safe" do
    file = header(0, 1, 480) <> track(event(0, meta(1, "hello")) <> eot(480))

    for size <- 0..(byte_size(file) - 1) do
      prefix = binary_part(file, 0, size)
      result = MIDI.parse(prefix)

      assert match?(%Audio{intrinsics: %{complete: false}}, result) or
               match?({:error, ^prefix}, result)
    end

    assert %{complete: false, warnings: [:truncated_chunk]} =
             FormatParser.parse(header(0, 1, 480) <> <<"MTrk", 0xFFFFFFFF::32, 0>>).intrinsics

    big = :binary.copy(<<7>>, 5000)

    assert %{
             duration_seconds: 0.0,
             tracks: [
               %{
                 warnings: [:metadata_payload_limit],
                 meta_events: [%{length: 5000, truncated: true, raw: raw} | _]
               }
             ]
           } =
             FormatParser.parse(header(0, 1, 480) <> track(event(0, meta(0x7F, big)) <> eot(0))).intrinsics

    assert byte_size(raw) == 4096
    many = :binary.copy(event(0, meta(1, "")), 8193) <> eot(0)

    assert %{
             duration_seconds: 0.0,
             tracks: [%{warnings: [:metadata_event_limit], meta_events: retained}]
           } = FormatParser.parse(header(0, 1, 480) <> track(many)).intrinsics

    assert length(retained) == 8192
  end

  test "default metrical tempo and file-wide track/chunk limits" do
    assert %{duration_seconds: 0.5} =
             FormatParser.parse(header(0, 1, 480) <> track(eot(480))).intrinsics

    too_many_tracks = header(1, 1025, 480) <> :binary.copy(track(eot(0)), 1025)

    assert %{
             complete: false,
             actual_track_count: 1025,
             duration_seconds: nil,
             warnings: [:track_limit],
             tracks: tracks
           } = FormatParser.parse(too_many_tracks).intrinsics

    assert length(tracks) == 1024

    too_many_chunks =
      header(0, 1, 480) <> :binary.copy(chunk("free", <<>>), 4097) <> track(eot(0))

    assert %{complete: false, duration_seconds: nil, warnings: warnings} =
             FormatParser.parse(too_many_chunks).intrinsics

    assert :chunk_limit in warnings
  end

  defp header(format, count, division, extension \\ <<>>),
    do: chunk("MThd", <<format::16, count::16, division::16, extension::binary>>)

  defp track(data), do: chunk("MTrk", data)
  defp chunk(type, data), do: <<type::binary-size(4), byte_size(data)::32, data::binary>>
  defp event(delta, body), do: vlq(delta) <> body
  defp meta(type, body), do: <<0xFF, type>> <> vlq(byte_size(body)) <> body
  defp eot(delta), do: event(delta, meta(0x2F, <<>>))
  defp vlq(value) when value < 128, do: <<value>>
  defp vlq(value) when value < 16_384, do: <<1::1, div(value, 128)::7, rem(value, 128)>>
end
