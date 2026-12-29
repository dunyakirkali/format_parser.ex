defmodule FormatParser.MP3Test do
  use ExUnit.Case, async: true
  alias FormatParser.Audio

  defp synch(n),
    do:
      <<0::1, div(n, 2_097_152)::7, 0::1, rem(div(n, 16_384), 128)::7, 0::1,
        rem(div(n, 128), 128)::7, 0::1, rem(n, 128)::7>>

  defp frame(id, data, version \\ 3, flags \\ 0) do
    case version do
      2 -> <<id::binary, byte_size(data)::24, data::binary>>
      3 -> <<id::binary, byte_size(data)::32, flags::16, data::binary>>
      4 -> <<id::binary, synch(byte_size(data))::binary, flags::16, data::binary>>
    end
  end

  defp tag(version, data, flags \\ 0) do
    header = <<"ID3", version, 0, flags, synch(byte_size(data))::binary>>

    footer =
      if version == 4 and Bitwise.band(flags, 0x10) != 0,
        do: <<"3DI", version, 0, flags, synch(byte_size(data))::binary>>,
        else: <<>>

    header <> data <> footer
  end

  defp mpeg(payload \\ <<>>, version \\ 3, index \\ 9, rate \\ 0, mode \\ 0, pad \\ 0) do
    header =
      <<0x7FF::11, version::2, 1::2, 1::1, index::4, rate::2, pad::1, 0::1, mode::2, 0::2, 0::1,
        1::1, 0::2>>

    # MPEG Layer III frame lengths independently calculated from the bitrate
    # and sampling-frequency tables (ISO/IEC 11172-3 and 13818-3).
    # All synthetic fixtures use rate index 0; fail if a new case is not listed.
    size =
      Map.fetch!(
        %{
          {3, 9, 0} => 417,
          {3, 8, 0} => 365,
          {2, 9, 0} => 261,
          {2, 8, 0} => 208,
          {0, 9, 0} => 522,
          {0, 8, 0} => 417
        },
        {version, index, rate}
      ) + pad

    header <> payload <> :binary.copy(<<0>>, size - 4 - byte_size(payload))
  end

  defp audio, do: mpeg() <> mpeg()
  defp meta(data), do: FormatParser.parse(data).intrinsics

  defp find_frame(meta, id) do
    meta.id3v2 |> Enum.flat_map(& &1.frames) |> Enum.find(&(&1.canonical_id == id))
  end

  defp fixed(data, n), do: data <> :binary.copy(<<0>>, n - byte_size(data))

  test "existing MP3 fixture matches independent codec properties and exact frame count" do
    data = File.read!("priv/test.mp3")
    result = FormatParser.parse(data)
    assert %Audio{format: :mp3, sample_rate_hz: 44_100, num_audio_channels: 2} = result
    m = result.intrinsics
    assert m.first_frame.bitrate_kbps == 128
    assert m.first_frame.mpeg_version == :"1"
    assert m.frame_count == 1062
    assert m.sample_count == 1_223_424
    assert m.audio_bytes == byte_size(data) - 10
    assert m.complete
    assert m.duration_source == :frame_scan
    assert_in_delta m.duration_seconds, 27.74204, 0.00001
    assert [%{version: 3, declared_size: 0}] = m.id3v2
  end

  test "real encoder Info/LAME-style header and gapless sample accounting" do
    result = FormatParser.parse(File.read!("priv/test-gapless-silence.mp3"))
    assert %Audio{format: :mp3, sample_rate_hz: 44_100, num_audio_channels: 1} = result
    m = result.intrinsics
    assert m.tags["TIT2"] == ["Synthetic silence"]
    assert m.vbr.kind == :info
    assert m.vbr.frame_count == 9
    assert m.frame_count == 10
    assert m.vbr.lame.encoder_delay == 576
    assert_in_delta m.gapless_duration_seconds, 0.2, 0.000001
    refute m.variable_bitrate
  end

  test "untagged MPEG versions and variable bitrate are detected with corroborating frames" do
    for {version, rate, samples} <- [{3, 44_100, 1152}, {2, 22_050, 576}, {0, 11_025, 576}] do
      result = FormatParser.parse(mpeg(<<>>, version, 9, 0, 3) <> mpeg(<<>>, version, 8, 0, 3, 1))
      assert result.sample_rate_hz == rate
      assert result.num_audio_channels == 1
      assert result.intrinsics.sample_count == 2 * samples
      assert result.intrinsics.variable_bitrate
    end

    assert FormatParser.parse(<<255, 251, 0, 0, 1, 2>>) == {:error, "Unknown"}
    assert FormatParser.parse(<<255, 241, 1, 2>>).format == :aac
  end

  test "Xing and VBRI header fields are parsed without reading frames as metadata" do
    xing = <<0::256, "Xing", 15::32, 100::32, 9000::32, 0::800, 95::32>>
    m = meta(mpeg(xing) <> mpeg())

    assert %{
             kind: :xing,
             frame_count: 100,
             byte_count: 9000,
             quality: 95,
             complete: true,
             toc: toc
           } = m.vbr

    assert length(toc) == 100
    assert m.duration_source == :xing
    assert_in_delta m.duration_seconds, 100 * 1152 / 44_100, 0.000001

    vbri =
      <<0::256, "VBRI", 1::16, 5::16, 20::16, 8000::32, 80::32, 2::16, 1::16, 2::16, 40::16,
        123::16, 456::16>>

    m = meta(mpeg(vbri) <> mpeg())

    assert %{kind: :vbri, frame_count: 80, entry_count: 2, toc: [123, 456], complete: true} =
             m.vbr

    assert m.duration_source == :vbri
  end

  test "v2.2 aliases, Latin1 and UTF16 text are decoded" do
    body =
      frame("TT2", <<0, "Caf", 233>>, 2) <>
        frame("TP1", <<1, 255, 254, ?A, 0, ?B, 0>>, 2) <>
        frame("PIC", <<0, "PNG", 3, "cover", 0, 1, 2, 3>>, 2)

    m = meta(tag(2, body) <> audio())
    assert m.tags["TIT2"] == ["Café"]
    assert m.tags["TPE1"] == ["AB"]
    picture = find_frame(m, "APIC")
    assert picture.id == "PIC"

    assert %{
             mime_type: "image/png",
             picture_kind: :front_cover,
             description: "cover",
             data_size: 3
           } = picture.value
  end

  test "v2.3 extended header and duplicate text fields" do
    extended = <<6::32, 0::16, 7::32>>
    body = extended <> frame("TIT2", <<0, "One">>) <> frame("TIT2", <<0, "Two">>) <> <<0::56>>
    m = meta(tag(3, body, 0x40) <> audio())

    assert [%{extended_header: %{size: 10, padding: 7}, padding_bytes: 7, complete: true}] =
             m.id3v2

    assert m.tags["TIT2"] == ["One", "Two"]
  end

  test "v2.4 synchsafe sizes, UTF8 multi-values, UTF16BE and footer" do
    body =
      frame("TPE1", <<3, "Å", 0, "Ö">>, 4) <>
        frame("TIT2", <<2, 0, ?H, 0, ?i>>, 4) <>
        frame("TXXX", <<3, "custom", 0, "value">>, 4) <>
        frame("TALB", <<3, String.duplicate("x", 200)::binary>>, 4)

    m = meta(tag(4, body, 0x10) <> audio())
    assert [%{footer: true, footer_valid: true, complete: true}] = m.id3v2
    assert m.tags["TPE1"] == ["Å", "Ö"]
    assert m.tags["TIT2"] == ["Hi"]
    assert m.tags["TALB"] == [String.duplicate("x", 200)]
    assert %{description: "custom", text: ["value"]} = find_frame(m, "TXXX").value
  end

  test "trailing ID3v2.4 footer locates tag instead of counting it as audio" do
    suffix = tag(4, frame("TIT2", <<3, "after">>, 4), 0x10)
    m = meta(audio() <> suffix)
    assert m.audio_region_end == 834
    assert m.complete and m.frame_count == 2
    assert m.tags["TIT2"] == ["after"]
    assert [%{footer_valid: true, offset: offset}] = m.id3v2
    assert offset == 834
  end

  test "global v2.3 unsynchronisation and per-frame v2.4 unsynchronisation" do
    unsynced =
      :binary.replace(frame("PRIV", <<"owner", 0, 255, 224>>), <<255, 224>>, <<255, 0, 224>>, [
        :global
      ])

    m = meta(tag(3, unsynced, 0x80) <> audio())
    assert [%{offset_space: :deunsynchronised_tag_body}] = m.id3v2
    assert %{owner: "owner", data: <<255, 224>>} = find_frame(m, "PRIV").value

    data = <<3, "key", 0, "val">>

    m =
      meta(
        tag(4, frame("TXXX", <<9, synch(byte_size(data))::binary, data::binary>>, 4, 0x41)) <>
          audio()
      )

    f = find_frame(m, "TXXX")
    assert f.flag_details.group_id == 9
    assert f.flag_details.data_length == byte_size(data)
    assert f.value.text == ["val"]
    m = meta(tag(4, frame("PRIV", <<"owner", 0, 255, 0, 224>>, 4, 2)) <> audio())
    assert %{data: <<255, 224>>} = find_frame(m, "PRIV").value
  end

  test "comments, lyrics, URLs, attached linked pictures, object and binary records" do
    data =
      frame("COMM", <<3, "eng", "comment", 0, "text">>, 4) <>
        frame("USLT", <<1, "eng", 255, 254, ?D, 0, 0, 0, ?L, 0>>, 4) <>
        frame("WXXX", <<3, "site", 0, "https://example.invalid">>, 4) <>
        frame("APIC", <<3, "-->", 0, 3, "front", 0, "https://example.invalid/cover.png">>, 4) <>
        frame("GEOB", <<3, "application/octet-stream", 0, "data.bin", 0, "object", 0, 1, 2>>, 4) <>
        frame("UFID", <<"owner", 0, 1, 2, 3>>, 4) <>
        frame("POPM", <<"me@example.invalid", 0, 200, 17::32>>, 4) <>
        frame("PCNT", <<23::32>>, 4)

    m = meta(tag(4, data) <> audio())
    assert %{language: "eng", description: "comment", text: "text"} = find_frame(m, "COMM").value
    assert %{description: "D", text: "L"} = find_frame(m, "USLT").value
    assert find_frame(m, "WXXX").value.url == "https://example.invalid"

    assert %{linked: true, uri: "https://example.invalid/cover.png", picture_kind: :front_cover} =
             find_frame(m, "APIC").value

    assert %{filename: "data.bin", data: <<1, 2>>} = find_frame(m, "GEOB").value
    assert %{owner: "owner", data: <<1, 2, 3>>} = find_frame(m, "UFID").value
    assert %{rating: 200, play_count: 17} = find_frame(m, "POPM").value
    assert find_frame(m, "PCNT").value.play_count == 23
  end

  test "timed metadata, relative volume and chapters expose typed values" do
    body =
      frame("ETCO", <<2, 4, 500::32, 5, 800::32>>, 4) <>
        frame("SYLT", <<3, "eng", 2, 1, "lyrics", 0, "a", 0, 100::32, "b", 0, 200::32>>, 4) <>
        frame("RVA2", <<"track", 0, 1, -512::signed-16, 8, 128>>, 4) <>
        frame("EQU2", <<0, "eq", 0, 200::16, -512::signed-16>>, 4) <>
        frame(
          "CHAP",
          <<"chapter", 0, 100::32, 200::32, 0xFFFFFFFF::32, 300::32,
            frame("TIT2", <<3, "chapter title">>, 4)::binary>>,
          4
        ) <>
        frame(
          "CTOC",
          <<"toc", 0, 3, 1, "chapter", 0, frame("TIT2", <<3, "contents">>, 4)::binary>>,
          4
        )

    m = meta(tag(4, body) <> audio())

    assert [%{timestamp: 500, type: 4}, %{timestamp: 800, type: 5}] =
             find_frame(m, "ETCO").value.events

    assert [%{text: "a", timestamp: 100}, %{text: "b", timestamp: 200}] =
             find_frame(m, "SYLT").value.entries

    assert [%{gain_db: -1.0, peak: <<128>>}] = find_frame(m, "RVA2").value.channels
    assert [%{frequency_hz: 100.0, gain_db: -1.0}] = find_frame(m, "EQU2").value.bands

    assert %{
             start_ms: 100,
             end_ms: 200,
             start_offset: nil,
             end_offset: 300,
             subframes: [%{value: %{text: ["chapter title"]}}]
           } =
             find_frame(m, "CHAP").value

    assert %{top_level: true, ordered: true, child_ids: ["chapter"]} = find_frame(m, "CTOC").value
  end

  test "legacy ID3v1.1 and APEv2 trailer do not affect frame scan" do
    value = "One" <> <<0>> <> "Two"
    item = <<byte_size(value)::little-32, 0::little-32, "Artist", 0, value::binary>>
    ape_size = byte_size(item) + 32

    ape_header =
      <<"APETAGEX", 2000::little-32, ape_size::little-32, 1::little-32, 0xA0000000::little-32,
        0::64>>

    ape_footer =
      <<"APETAGEX", 2000::little-32, ape_size::little-32, 1::little-32, 0x80000000::little-32,
        0::64>>

    v1 =
      <<"TAG", fixed("Title", 30)::binary, fixed("Artist", 30)::binary,
        fixed("Album", 30)::binary, "2026", fixed("Comment", 28)::binary, 0, 7, 17>>

    m = meta(audio() <> ape_header <> item <> ape_footer <> v1)
    assert m.complete and m.frame_count == 2
    assert m.audio_region_end == 834
    assert %{title: "Title", artist: "Artist", track: 7, genre_id: 17, version: "1.1"} = m.id3v1

    assert %{
             header_present: true,
             complete: true,
             items: [%{key: "Artist", value: %{text: ["One", "Two"]}}]
           } = m.ape
  end

  test "unknown and compressed/encrypted frames retain bounded raw data" do
    bytes = :binary.copy(<<14>>, 70_000)
    body = frame("XABC", bytes) <> frame("TIT2", <<100::32, 3, 11, 12>>, 3, 0xC0)
    m = meta(tag(3, body) <> audio())
    f = find_frame(m, "XABC")
    assert f.value.data_size == 70_000
    assert byte_size(f.value.data) == 65_536
    refute f.value.data_complete
    compressed = find_frame(m, "TIT2")
    assert compressed.flag_details.decompressed_size == 100
    assert compressed.flag_details.encryption_method == 3
    assert compressed.flag_details.compressed and compressed.flag_details.encrypted
    assert compressed.warnings == [:unsupported_frame_encoding]
  end

  test "truncated tags and frames preserve observed metadata without inventing duration" do
    binary = <<"ID3", 3, 0, 0, synch(100)::binary, "TIT2", 99::32, 0::16, 0, "hi">>
    m = meta(binary)
    assert [%{complete: false, warnings: warnings, frames: [%{complete: false}]}] = m.id3v2
    assert :truncated_id3_tag in warnings
    assert m.duration_seconds == nil
    m = meta(tag(3, <<>>) <> audio() <> binary_part(mpeg(), 0, 30))
    refute m.complete
    assert m.duration_seconds == nil
    assert [{:truncated_audio_frame, _}] = m.warnings
  end

  test "tag and record limits, random malformed ID3 frames" do
    frames = :binary.copy(frame("TIT2", <<0, "x">>), 4200)
    m = meta(tag(3, frames) <> audio())
    assert [%{frames: parsed, warnings: [{:id3_frame_limit, _}]}] = m.id3v2
    assert length(parsed) == 4096
    :rand.seed(:exsss, {2026, 12, 27})

    for i <- 1..3000 do
      version = 2 + rem(i, 3)
      data = :rand.bytes(:rand.uniform(128) - 1)
      id = if version == 2, do: "TXX", else: "TXXX"

      assert %Audio{format: :mp3} =
               FormatParser.parse(tag(version, frame(id, data, version)) <> audio())
    end
  end
end
