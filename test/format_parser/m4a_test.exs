defmodule FormatParser.M4ATest do
  use ExUnit.Case, async: true
  alias FormatParser.Audio
  alias FormatParser.Video

  test "AAC MP4 fixture distinguishes media duration from edited presentation" do
    parsed = FormatParser.parse(File.read!("priv/test-aac-container.m4a"))
    assert %Audio{format: :m4a, num_audio_channels: 2, sample_rate_hz: 44_100} = parsed
    metadata = parsed.intrinsics
    assert %{codec: "mp4a", duration_seconds: 0.25, sample_count: 12, warnings: []} = metadata
    assert_in_delta metadata.media_duration_seconds, 12_049 / 44_100, 0.000001
    assert metadata.tags["©nam"] == ["Synthetic AAC silence"]
    assert metadata.tags["trkn"] == [%{number: 3, total: 9}]
    assert metadata.tags["disk"] == [%{number: 1, total: 2}]
    assert [track] = metadata.tracks
    assert track.sample_table.sample_sizes.total_bytes == 87
    assert track.sample_table.timing.sample_count == 12
    assert_in_delta metadata.average_bitrate_bps, 87 * 8 / (12_049 / 44_100), 0.000001

    assert [%{effective_sample_rate_hz: 44_100, effective_channels: 2}] =
             track.sample_descriptions
  end

  test "ALAC fixture uses codec configuration instead of misleading sample entry depth" do
    parsed = FormatParser.parse(File.read!("priv/test-alac-container.m4a"))
    assert %Audio{format: :m4a, sample_rate_hz: 48_000, num_audio_channels: 1} = parsed

    assert %{codec: "alac", bits_per_sample: 24, duration_seconds: 0.2, sample_count: 3} =
             parsed.intrinsics

    assert parsed.intrinsics.tags["title"] == ["Synthetic ALAC silence"]
  end

  test "fragmented generic ISO audio-only file extracts run defaults and complete aggregates" do
    file = File.read!("priv/test-fragmented-audio.mp4")

    assert %Audio{format: :m4a, sample_rate_hz: 48_000, num_audio_channels: 1} =
             parsed = FormatParser.parse(file)

    assert %{fragmented: true, sample_count: 11, warnings: [], tracks: [track]} =
             parsed.intrinsics

    assert %{
             complete: true,
             sample_duration: 10_624,
             media_bytes: 59,
             sample_count: 11,
             fragment_count: 3
           } = track.fragment_summary

    assert_in_delta parsed.intrinsics.duration_seconds, 10_624 / 48_000, 0.000001
    assert_in_delta parsed.intrinsics.average_bitrate_bps, 59 * 8 / (10_624 / 48_000), 0.000001
  end

  test "generic classification requires a complete audio-only movie and never consumes image brands" do
    assert %Audio{format: :m4a} = FormatParser.parse(ftyp("mp42") <> box("moov", track("soun")))

    assert %Video{format: :mp4} =
             FormatParser.parse(ftyp("mp42") <> box("moov", track("soun") <> track("vide")))

    assert %Video{format: :mp4} =
             FormatParser.parse(ftyp("mp42") <> box("moov", track("soun")) <> <<1, 2>>)

    assert {:error, _} = Audio.parse(ftyp("avif") <> box("moov", track("soun")))
    assert {:error, _} = Audio.parse(ftyp("M4A ") <> box("moov", track("vide")))

    assert %Audio{format: :m4a, intrinsics: %{warnings: [:missing_movie_header]}} =
             FormatParser.parse(ftyp("M4A "))
  end

  test "64-bit timing and edit lists, compact sizes, composition and chunk offsets" do
    timing =
      box(
        "mdhd",
        <<1, 0::24, 2_082_844_801::64, 2_082_844_802::64, 1000::32, 3000::64, 0x15C7::16, 0::16>>
      )

    movie = box("mvhd", <<1, 0::24, 0::64, 0::64, 1000::32, 2000::64>>)
    edits = box("edts", box("elst", <<1, 0::24, 1::32, 2000::64, -1::signed-64, 1::16, 0::16>>))
    sizes = box("stz2", <<0::32, 0::24, 4, 3::32, 1::4, 2::4, 3::4, 0::4>>)

    stbl =
      box(
        "stbl",
        sizes <>
          box("ctts", <<1, 0::24, 1::32, 3::32, -20::signed-32>>) <>
          box("co64", <<0::32, 1::32, 0x100000005::64>>)
      )

    mdia = box("mdia", timing <> handler("soun") <> box("minf", stbl))
    parsed = FormatParser.parse(ftyp("M4A ") <> box("moov", movie <> box("trak", edits <> mdia)))

    assert %{duration_seconds: 2.0, media_duration_seconds: 3.0, sample_count: 3, tracks: [t]} =
             parsed.intrinsics

    assert %{version: 1, language: "eng", creation_time: "1970-01-01T00:00:01Z"} = t.media_header
    assert [%{segment_duration: 2000, media_time: -1}] = t.edit_list.entries
    assert %{entries: [1, 2, 3], total_bytes: 6, complete: true} = t.sample_table.sample_sizes
    assert [%{sample_offset: -20}] = t.sample_table.composition_offsets.entries
    assert t.sample_table.chunk_offsets.entries == [0x100000005]
  end

  test "mixed initial-table and fragment statistics use both sets of sample bytes and durations" do
    movie = box("mvhd", <<0::32, 0::64, 1000::32, 0::32>>)
    tkhd = box("tkhd", <<0, 1::24, 0::64, 7::32, 0::32, 0::32, 0::64, 0::64, 0::288, 0::64>>)
    mdhd = box("mdhd", <<0::32, 0::64, 1000::32, 0::32, 0::32>>)

    tables =
      box("stts", <<0::32, 1::32, 1::32, 1000::32>>) <> box("stsz", <<0::32, 100::32, 1::32>>)

    track =
      box(
        "trak",
        tkhd <> box("mdia", mdhd <> handler("soun") <> box("minf", box("stbl", tables)))
      )

    init = ftyp("M4A ") <> box("moov", movie <> track)

    frag =
      box("tfhd", <<0, 0x18::24, 7::32, 1000::32, 300::32>>) <>
        box("tfdt", <<0::32, 1000::32>>) <> box("trun", <<0::32, 1::32>>)

    file = init <> box("moof", box("traf", frag))
    parsed = FormatParser.parse(file)

    assert %{
             sample_count: 2,
             duration_seconds: 2.0,
             media_duration_seconds: 2.0,
             average_bitrate_bps: 1600.0
           } = parsed.intrinsics

    partial = FormatParser.parse(file <> <<0, 1>>)
    assert partial.intrinsics.average_bitrate_bps == nil
    assert partial.intrinsics.sample_count == nil
  end

  test "metadata preserves repeated values, freeform, typed integers and artwork summaries" do
    name = <<0xA9, "nam">>

    tags =
      box(name, data(1, "One")) <>
        box(name, data(2, <<0x65E5::16>>)) <>
        box(
          "----",
          box("mean", <<0::32, "com.example">>) <>
            box("name", <<0::32, "key">>) <> data(1, "value")
        ) <>
        box("test", data(21, <<-7::signed-16>>)) <> box("covr", data(14, <<137, "PNG">>))

    meta = box("meta", <<0::32>> <> box("ilst", tags))
    parsed = FormatParser.parse(ftyp("M4A ") <> box("moov", box("udta", meta)))
    assert parsed.intrinsics.tags["©nam"] == ["One", "日"]
    assert parsed.intrinsics.tags["----:com.example:key"] == ["value"]
    assert parsed.intrinsics.tags["test"] == [-7]

    assert [%{kind: :artwork, mime_type: "image/png", byte_size: 4}] =
             parsed.intrinsics.tags["covr"]
  end

  test "extended box sizes, UUID inventory and zero-sized media data do not retain payload" do
    file =
      ftyp("M4A ") <>
        <<1::32, "moov", 16::64>> <> <<24::32, "uuid", 0::128>> <> <<0::32, "mdat", 1, 2, 3>>

    parsed = FormatParser.parse(file)

    assert [_, %{type: "moov", header_size: 16}, %{type: "uuid", uuid: <<0::128>>}, mdat] =
             parsed.intrinsics.boxes

    assert %{type: "mdat", size_field: 0, data_length: 3} = mdat
    refute Map.has_key?(mdat, :data)
  end

  test "truncated prefixes and oversized lengths never produce invented payload aggregates" do
    fixture = File.read!("priv/test-fragmented-audio.mp4")

    for size <- 0..(byte_size(fixture) - 1) do
      part = binary_part(fixture, 0, size)
      assert match?(%Audio{}, Audio.parse(part)) or match?({:error, ^part}, Audio.parse(part))
    end

    assert %Audio{intrinsics: %{warnings: [{:invalid_box_size, _} | _]}} =
             Audio.parse(ftyp("M4A ") <> <<1::32, "moov", 0xFFFFFFFFFFFFFFFF::64>>)

    assert %Audio{intrinsics: %{warnings: warnings}} =
             Audio.parse(ftyp("M4A ") <> :binary.copy(box("free", <<>>), 10_001))

    assert Enum.any?(warnings, &match?({:box_count_limit, _}, &1))
  end

  defp ftyp(brand), do: box("ftyp", <<brand::binary-size(4), 0::32, brand::binary-size(4)>>)
  defp box(type, body), do: <<byte_size(body) + 8::32, type::binary-size(4), body::binary>>
  defp handler(type), do: box("hdlr", <<0::32, 0::32, type::binary-size(4), 0::96, "Test", 0>>)
  defp track(type), do: box("trak", box("mdia", handler(type)))
  defp data(kind, body), do: box("data", <<0, kind::24, 0::32, body::binary>>)
end
