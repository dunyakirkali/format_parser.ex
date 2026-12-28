defmodule FormatParser.AIFFTest do
  use ExUnit.Case, async: true
  alias FormatParser.Audio

  defp chunk(id, body),
    do:
      <<id::binary-size(4), byte_size(body)::32, body::binary,
        0::size(rem(byte_size(body), 2) * 8)>>

  defp form(kind, chunks, trailing \\ <<>>) do
    data = IO.iodata_to_binary(chunks)
    <<"FORM", 4 + byte_size(data)::32, kind::binary-size(4), data::binary, trailing::binary>>
  end

  defp rate44100, do: <<0::1, 16_398::15, 0xAC44000000000000::64>>

  defp common(channels \\ 2, frames \\ 4, bits \\ 16, rate \\ rate44100()),
    do: <<channels::16, frames::32, bits::16, rate::binary-size(10)>>

  defp pstring(text),
    do: <<byte_size(text), text::binary, 0::size(rem(byte_size(text) + 1, 2) * 8)>>

  defp sound(data, offset \\ 0, block \\ 0),
    do: <<offset::32, block::32, data::binary>>

  defp meta(kind, chunks), do: FormatParser.parse(form(kind, chunks)).intrinsics
  defp values(meta, id), do: for(c <- meta.chunks, c.id == id, do: c.value)
  defp marker(id, position, name), do: <<id::signed-16, position::32, pstring(name)::binary>>

  test "existing AIFF file matches independent ffprobe stream properties and retains trailing ID3" do
    binary = File.read!("priv/test.aiff")
    result = FormatParser.parse(binary)
    assert %Audio{format: :aiff, sample_rate_hz: 44_100, num_audio_channels: 2} = result
    m = result.intrinsics
    assert m.num_frames == 46_433
    assert m.sample_count == 46_433
    assert m.bits_per_sample == 16
    assert m.codec == :pcm_signed_big
    assert_in_delta m.duration_seconds, 1.052902, 0.000001
    assert m.sound_data_bytes == 185_732
    assert_in_delta m.average_bitrate_bps, 1_411_200.0, 0.000001
    assert m.text["AUTH"] == ["bermannoah"]
    assert Enum.map(m.chunks, & &1.id) == ["COMM", "AUTH", "ANNO", "SSND", "ID3 "]
    assert [%{tags: [_ | _]}] = values(m, "ID3 ")
    assert m.warnings == []
  end

  test "independent AIFC sowt fixture is 48 kHz mono with big-endian metadata and little-endian samples" do
    result = FormatParser.parse(File.read!("priv/test-aifc-silence.aifc"))
    assert %Audio{format: :aifc, sample_rate_hz: 48_000, num_audio_channels: 1} = result
    m = result.intrinsics
    assert m.codec == :pcm_signed_little
    assert m.byte_order == :big
    assert m.compression_type == "sowt"
    assert m.num_frames == 4800 and m.sample_count == 4800
    assert m.duration_seconds == 0.1
    assert m.sound_data_bytes == 9600
    assert m.format_version.version_1
    assert m.warnings == []
  end

  test "real IMA4 fixture corrects codec packet count to decoded sample frames" do
    result = FormatParser.parse(File.read!("priv/test-aifc-ima4-silence.aifc"))
    assert %Audio{format: :aifc, sample_rate_hz: 22_050, num_audio_channels: 1} = result
    m = result.intrinsics
    assert m.codec == :ima_adpcm
    assert m.num_frames == 35
    assert m.sample_count == 2240
    assert m.duration_source == :comm_packet_count
    assert_in_delta m.duration_seconds, 0.101587, 0.000001
    assert m.sound_data_bytes == 1190
  end

  test "chunk order, duplicate annotations and odd word padding are preserved" do
    binary =
      form(
        "AIFF",
        [
          chunk("ANNO", "a"),
          chunk("SSND", sound(<<0::128>>)),
          chunk("NAME", "title"),
          chunk("COMM", common()),
          chunk("ANNO", "second")
        ],
        "outside"
      )

    m = FormatParser.parse(binary).intrinsics
    assert m.text == %{"ANNO" => ["a", "second"], "NAME" => ["title"]}
    assert m.num_frames == 4
    assert m.trailing_bytes == 7
    assert :trailing_bytes in m.warnings
    assert Enum.map(m.chunks, & &1.offset) == [12, 22, 54, 68, 94]
    assert Enum.map(m.chunks, & &1.id) == ["ANNO", "SSND", "NAME", "COMM", "ANNO"]
  end

  test "extended rate preserves fraction and invalid infinity or sign without overflow" do
    half = <<0::1, 16_383::15, 0xC000000000000000::64>>
    result = FormatParser.parse(form("AIFF", [chunk("COMM", common(1, 3, 16, half))]))
    assert result.sample_rate_hz == 1.5
    assert result.intrinsics.duration_seconds == 2.0

    for rate <- [
          <<0::1, 0x7FFF::15, 0x8000000000000000::64>>,
          <<1::1, 16_398::15, 0xAC44000000000000::64>>,
          <<0::1, 1::15, 0x8000000000000000::64>>,
          <<0::1, 0::15, 0::64>>
        ] do
      m = meta("AIFF", [chunk("COMM", common(1, 2, 16, rate))])
      assert m.duration_seconds == nil
      assert {:invalid_sample_rate, 12} in m.warnings
      assert is_map(m.common.sample_rate_extended)
    end
  end

  test "SSND alignment bytes are excluded and absolute sample offset is exact" do
    binary =
      form("AIFF", [
        chunk("COMM", common(1, 2, 16)),
        chunk("SSND", sound(<<1, 2, 3, 4, 5, 6>>, 2, 512))
      ])

    m = FormatParser.parse(binary).intrinsics

    assert [
             %{offset: 2, block_size: 512, data_size: 4, available_data_size: 4, complete: true} =
               data
           ] = m.sound_data

    assert binary_part(binary, data.sample_data_offset, 4) == <<3, 4, 5, 6>>
  end

  test "MARK and INST record loop references and note/velocity ranges" do
    markers = <<2::16, marker(1, 5, "a")::binary, marker(2, 20, "loop")::binary>>

    inst =
      <<60, -3::signed-8, 10, 90, 1, 127, -6::signed-16, 1::16, 1::16, 2::16, 2::16, 2::16,
        1::16>>

    m = meta("AIFF", [chunk("COMM", common()), chunk("MARK", markers), chunk("INST", inst)])
    assert m.markers == [%{id: 1, position: 5, name: "a"}, %{id: 2, position: 20, name: "loop"}]

    assert %{base_note: 60, detune_cents: -3, gain_db: -6, low_velocity: 1, high_velocity: 127} =
             m.instrument

    assert m.instrument.sustain_loop == %{
             mode: :forward,
             play_mode: 1,
             begin_marker_id: 1,
             end_marker_id: 2
           }

    assert m.instrument.release_loop.mode == :forward_backward
  end

  test "COMT timestamps, marker link and odd comment padding" do
    data =
      <<2::16, 2_082_844_800::32, 1::signed-16, 3::16, "abc", 0, 2_082_844_801::32, 0::signed-16,
        2::16, "xy">>

    m = meta("AIFF", [chunk("COMM", common()), chunk("COMT", data)])

    assert [
             %{datetime: "1970-01-01T00:00:00Z", marker_id: 1, text: "abc"},
             %{datetime: "1970-01-01T00:00:01Z", marker_id: 0, text: "xy"}
           ] = m.comments

    assert [%{count: 2, complete: true}] = values(m, "COMT")
  end

  test "SAXL, AESD, APPL, MIDI and duplicate unknown chunks retain bounded metadata" do
    sax = <<2::16, 1::signed-16, 3::16, 1, 2, 3, 0, 2::signed-16, 2::16, 4, 5>>

    m =
      meta("AIFC", [
        chunk("FVER", <<0xA2805140::32>>),
        chunk("COMM", common() <> "NONE" <> pstring("PCM")),
        chunk("SAXL", sax),
        chunk("AESD", <<0::192>>),
        chunk("APPL", <<"stoc", 3, "app", 1, 2>>),
        chunk("MIDI", <<0xF0, 0x7D, 0xF7>>),
        chunk("zzzz", "x"),
        chunk("zzzz", "y")
      ])

    assert [
             %{
               accelerators: [%{marker_id: 1, data: <<1, 2, 3>>}, %{marker_id: 2, data: <<4, 5>>}]
             }
           ] = values(m, "SAXL")

    assert [%{data_size: 24}] = values(m, "AESD")
    assert [%{signature: "stoc", application_name: "app"}] = values(m, "APPL")
    assert [%{data: <<0xF0, 0x7D, 0xF7>>}] = values(m, "MIDI")
    assert [%{data: "x"}, %{data: "y"}] = values(m, "zzzz")
  end

  test "PEAK and CHAN retain numeric flags and non-finite float bits" do
    peak = <<1::32, 123::32, 0.5::float-32, 12::32, 0x7FC00000::32, 5::32>>
    chan = <<0::32, 3::32, 1::32, 1::32, 2::32, 1.0::float-32, -0.5::float-32, 0x7F800000::32>>
    m = meta("AIFF", [chunk("COMM", common()), chunk("PEAK", peak), chunk("CHAN", chan)])

    assert [
             %{
               version: 1,
               timestamp: 123,
               peaks: [%{value: 0.5, position: 12}, %{value: nil, value_bits: 0x7FC00000}]
             }
           ] = values(m, "PEAK")

    assert [
             %{
               layout_tag: 0,
               channel_bitmap: 3,
               descriptions: [%{label: 1, flags: 2, coordinates: [1.0, -0.5, nil]}]
             }
           ] = values(m, "CHAN")
  end

  test "AIFC unknown and Microsoft ACM codec declarations do not invent duration" do
    for {type, codec} <- [{<<"ms", 2::16>>, :microsoft_acm}, {"zzzz", :unknown}] do
      m = meta("AIFC", [chunk("COMM", common() <> type <> pstring("custom"))])
      assert m.compression_type == type
      assert m.codec == codec
      assert m.duration_seconds == nil
      assert :missing_or_invalid_fver in m.warnings
    end
  end

  test "truncated sound data retains count and incomplete actual length" do
    binary =
      <<"FORM", 100::32, "AIFF", chunk("COMM", common())::binary, "SSND", 64::32, 1::32, 0::32,
        255, 0, 0>>

    m = FormatParser.parse(binary).intrinsics
    assert :invalid_or_truncated_form_size in m.warnings
    assert [{:truncated_chunk, _}] = Enum.filter(m.warnings, &match?({:truncated_chunk, _}, &1))
    assert [%{data_size: 55, available_data_size: 2, complete: false}] = m.sound_data
    assert m.average_bitrate_bps == nil
  end

  test "not AIFF or AIFC even with COMM marker" do
    not_audio = form("8SVX", [chunk("COMM", common())])
    assert FormatParser.Audio.parse(not_audio) == {:error, not_audio}
  end

  test "bounded raw payloads, malformed records and directory limits" do
    large = :binary.copy(<<42>>, 70_000)

    m =
      meta("AIFF", [
        chunk("COMM", common()),
        chunk("TEST", large),
        chunk("MARK", <<10::16, marker(4, 8, "ok")::binary, 1>>)
      ])

    assert [%{data_size: 70_000, data_complete: false, data: prefix}] = values(m, "TEST")
    assert byte_size(prefix) == 65_536
    assert [%{markers: [%{id: 4}], complete: false}] = values(m, "MARK")
    m = meta("AIFF", [chunk("COMM", common()) | List.duplicate(chunk("ANNO", <<>>), 4100)])
    assert length(m.chunks) == 4096
    assert Enum.any?(m.warnings, &match?({:chunk_count_limit, _}, &1))
  end

  test "aggregate record counts, metadata budget, and seeded malformed payloads" do
    many = <<5000::16, :binary.copy(marker(1, 0, ""), 5000)::binary>>
    m = meta("AIFF", [chunk("COMM", common()), chunk("MARK", many)])
    assert [%{count: 5000, markers: markers, complete: false}] = values(m, "MARK")
    assert length(markers) == 4096
    m = meta("AIFF", [chunk("COMM", common()) | List.duplicate(chunk("MARK", many), 5)])
    assert Enum.map(values(m, "MARK"), &length(&1.markers)) == [4096, 4096, 4096, 4096, 0]

    big = :binary.copy(<<0>>, 65_536)
    m = meta("AIFF", [chunk("COMM", common()) | List.duplicate(chunk("TEST", big), 130)])
    assert length(m.chunks) == 131
    assert Enum.any?(m.warnings, &match?({:metadata_decode_budget, _}, &1))
    assert List.last(m.chunks).value == nil

    :rand.seed(:exsss, {2026, 12, 28})
    ids = ["COMM", "SSND", "MARK", "COMT", "INST", "CHAN", "PEAK", "FVER", "SAXL", "APPL", "ID3 "]

    for i <- 1..3000 do
      payload = :rand.bytes(:rand.uniform(80) - 1)

      assert %Audio{format: :aiff} =
               FormatParser.parse(
                 form("AIFF", [chunk(Enum.at(ids, rem(i, length(ids))), payload)])
               )
    end
  end
end
