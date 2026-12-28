defmodule FormatParser.BMFFVideoTest do
  use ExUnit.Case, async: true
  alias FormatParser.{Audio, Video}
  alias FormatParser.Video.BMFF

  test "existing MP4 and MOV fixtures match independently inspected video/audio metadata" do
    for {path, format} <- [{"priv/test.mp4", :mp4}, {"priv/test.mov", :mov}] do
      assert %Video{format: ^format, width_px: 480, height_px: 270, intrinsics: m} =
               FormatParser.parse(File.read!(path))

      assert %{
               codec: "avc1",
               sample_count: 901,
               average_frame_rate_fps: 30.0,
               video_track_count: 1,
               audio_track_count: 1,
               warnings: []
             } = m

      assert [video, audio] = m.tracks
      assert video.handler.type == "vide"
      assert video.sample_table.timing.sample_count == 901

      assert [%{codec: "mp4a", effective_sample_rate_hz: 48_000, effective_channels: 2}] =
               audio.sample_descriptions

      assert_in_delta m.media_duration_seconds, 901 / 30, 0.000001
    end
  end

  test "solid-color AVC MP4 and silent AAC fixture detects generic isom brand and tags" do
    assert %Video{format: :mp4, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-avc.mp4"))

    assert %{
             major_brand: "isom",
             codec: "avc1",
             duration_seconds: 0.5,
             sample_count: 6,
             average_frame_rate_fps: 12.0,
             video_track_count: 1,
             audio_track_count: 1,
             warnings: []
           } = m

    assert m.tags["©nam"] == ["Synthetic AVC silence"]
    assert [video, audio] = m.tracks

    assert %{effective_sample_rate_hz: 48_000, effective_channels: 1} =
             hd(audio.sample_descriptions)

    config = hd(video.sample_descriptions).configuration

    assert %{
             value: %{
               profile: 100,
               nal_length_size: 4,
               sps_count: 1,
               pps_count: 1,
               complete: true
             }
           } = Enum.find(config, &(&1.type == "avcC"))
  end

  test "MOV ProRes/PCM fixture extracts codec, bit depth, field and QuickTime legacy text" do
    assert %Video{format: :mov, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-prores.mov"))

    assert %{
             codec: "apco",
             sample_count: 4,
             duration_seconds: 0.4,
             average_frame_rate_fps: 10.0,
             video_track_count: 1,
             audio_track_count: 1,
             warnings: []
           } = m

    assert m.tags["©nam"] == ["Synthetic ProRes silence"]
    assert [video, audio] = m.tracks

    assert %{value: %{field_count: 1}} =
             Enum.find(hd(video.sample_descriptions).configuration, &(&1.type == "fiel"))

    assert [
             %{
               codec: "sowt",
               effective_bits_per_sample: 16,
               effective_sample_rate_hz: 48_000,
               effective_channels: 1
             }
           ] = audio.sample_descriptions
  end

  test "fragmented audiovisual fixture uses video sample duration for FPS and longest presentation" do
    assert %Video{format: :mp4, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-fragmented-video.mp4"))

    assert %{
             fragmented: true,
             duration_seconds: 0.625,
             media_duration_seconds: 0.5,
             sample_count: 4,
             average_frame_rate_fps: 8.0,
             warnings: []
           } = m

    assert [video, audio] = m.tracks
    assert %{complete: true, sample_count: 4} = video.fragment_summary
    assert %{complete: true, sample_count: 25} = audio.fragment_summary
    assert audio.duration_seconds == 0.625
  end

  test "visual entry and track matrix expose coded dimensions, display rotation and sample timing" do
    matrix =
      <<0::signed-32, 65_536::signed-32, 0::32, -65_536::signed-32, 0::32, 0::32, 0::64,
        0x40000000::32>>

    properties =
      box("pasp", <<4::32, 3::32>>) <>
        box("clap", <<64::32, 1::32, 48::32, 1::32, -1::signed-32, 2::32, 0::32, 1::32>>) <>
        box("colr", <<"nclx", 9::16, 16::16, 9::16, 1::1, 0::7>>) <>
        box("mdcv", <<1::16, 2::16, 3::16, 4::16, 5::16, 6::16, 7::16, 8::16, 1000::32, 2::32>>) <>
        box("clli", <<1000::16, 400::16>>) <>
        box("fiel", <<2, 1>>) <> box("btrt", <<100::32, 200::32, 150::32>>)

    file = ftyp("isom") <> movie(matrix, entry("avc1", properties))

    assert %Video{format: :mp4, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(file)

    assert %{
             rotation_clockwise_degrees: 90,
             display_width_px: 48,
             display_height_px: 64,
             average_frame_rate_fps: 2.0,
             sample_count: 2
           } = m

    assert [t] = m.tracks
    assert %{graphics_mode: 64, operation_color: {1, 2, 3}} = t.video_header
    assert [%{compressor_name: "Test", depth: 24, configuration: config}] = t.sample_descriptions
    by_type = Map.new(config, &{&1.type, &1.value})
    assert by_type["pasp"] == %{horizontal_spacing: 4, vertical_spacing: 3}
    assert %{width: {64, 1}, horizontal_offset: {-1, 2}} = by_type["clap"]
    assert %{color_primaries: 9, transfer_characteristics: 16, full_range: true} = by_type["colr"]
    assert %{max_content_light_level: 1000, max_frame_average_light_level: 400} = by_type["clli"]
    assert %{max_luminance: 1000, min_luminance: 2} = by_type["mdcv"]
    assert %{field_count: 2, field_detail: 1} = by_type["fiel"]
    assert %{average_bitrate_bps: 150} = by_type["btrt"]
    assert t.sample_table.chunk_offsets.entries == [0x100000001]
    assert t.sample_table.sync_samples.entries == [1]
  end

  test "HEVC, AV1, VP9, encrypted and unknown codec configurations remain independently identifiable" do
    hevc =
      <<1, 0::2, 0::1, 1::5, 0::32, 0::48, 120, 0xF::4, 0::12, 0x3F::6, 0::2, 0x3F::6, 1::2,
        0x1F::5, 2::3, 0x1F::5, 2::3, 0::16, 0::2, 1::3, 1::1, 3::2, 1, 1::1, 0::1, 33::6, 1::16,
        2::16, 0x42, 1>>

    av1 = <<1::1, 1::7, 0::3, 8::5, 0::1, 1::1, 0::1, 0::1, 1::1, 1::1, 0::2, 0::3, 0::1, 0::4>>
    vp9 = <<1, 0::24, 2, 30, 10::4, 1::3, 1::1, 9, 16, 9, 0::16>>

    sinf =
      box(
        "sinf",
        box("frma", "avc1") <>
          box("schm", <<0::32, "cenc", 1::32>>) <> box("schi", box("tenc", <<0::32, 1, 2, 3>>))
      )

    entries =
      entry("hvc1", box("hvcC", hevc)) <>
        entry("av01", box("av1C", av1)) <> entry("vp09", box("vpcC", vp9)) <> entry("encv", sinf)

    file = ftyp("mp42") <> movie(identity(), entries, 4)
    assert [%{sample_descriptions: [h, a, v, e]}] = FormatParser.parse(file).intrinsics.tracks

    assert [
             %{
               type: "hvcC",
               value: %{
                 bit_depth_luma: 10,
                 bit_depth_chroma: 10,
                 arrays_complete: true,
                 arrays: [%{nal_unit_type: 33, nal_count: 1}]
               }
             }
           ] = h.configuration

    assert [%{type: "av1C", value: %{high_bitdepth: true, profile: 0, level: 8}}] =
             a.configuration

    assert [%{type: "vpcC", value: %{bit_depth: 10, profile: 2, full_range: true}}] =
             v.configuration

    assert [
             %{
               type: "sinf",
               value: %{
                 original_format: %{prefix: "avc1"},
                 scheme: %{type: "cenc"},
                 track_encryption: [_]
               }
             }
           ] = e.configuration
  end

  test "routing preserves audio-only and image brands; legacy QuickTime requires video track" do
    assert %Audio{format: :m4a} = FormatParser.parse(File.read!("priv/test-fragmented-audio.mp4"))
    movie = movie(identity(), entry("avc1", <<>>))
    assert {:error, _} = Video.parse(ftyp("avif") <> movie)
    assert {:error, _} = Video.parse(ftyp("zzzz") <> movie)
    assert %Video{format: :mov} = FormatParser.parse(movie)
    assert {:error, _} = BMFF.parse(box("free", <<1, 2>>) <> box("moov", <<>>))
    assert %Video{format: :mp4} = Video.parse(<<0::32, "ftypmp42">>)
  end

  test "truncated prefixes, invalid codec payloads and huge lengths remain bounded" do
    file =
      ftyp("mp42") <>
        movie(identity(), entry("avc1", box("avcC", <<1, 100, 0, 10, 255, 225, 0, 255>>)))

    for size <- 0..(byte_size(file) - 1) do
      part = binary_part(file, 0, size)
      result = Video.parse(part)
      assert match?(%Video{}, result) or match?({:error, ^part}, result)
    end

    assert [%{sample_descriptions: [%{configuration: [%{value: %{complete: false}}]}]}] =
             FormatParser.parse(file).intrinsics.tracks

    bad = ftyp("mp42") <> <<1::32, "moov", 0xFFFFFFFFFFFFFFFF::64>>

    assert %Video{intrinsics: %{warnings: [{:invalid_box_size, _}, :missing_movie_header]}} =
             FormatParser.parse(bad)
  end

  defp identity, do: <<65_536::32, 0::64, 0::32, 65_536::32, 0::32, 0::64, 0x40000000::32>>
  defp ftyp(brand), do: box("ftyp", <<brand::binary-size(4), 0::32, brand::binary-size(4)>>)
  defp box(type, data), do: <<byte_size(data) + 8::32, type::binary-size(4), data::binary>>

  defp entry(type, children) do
    box(
      type,
      <<0::48, 1::16, 0::128, 64::16, 48::16, 72 * 65_536::32, 72 * 65_536::32, 0::32, 1::16, 4,
        "Test", 0::216, 24::16, -1::signed-16, children::binary>>
    )
  end

  defp movie(matrix, entries, count \\ 1) do
    mvhd = box("mvhd", <<0::32, 0::64, 1000::32, 1000::32>>)

    tkhd =
      box(
        "tkhd",
        <<0, 1::24, 0::64, 1::32, 0::32, 1000::32, 0::64, 0::64, matrix::binary, 64 * 65_536::32,
          48 * 65_536::32>>
      )

    mdhd = box("mdhd", <<0::32, 0::64, 1000::32, 1000::32, 0x15C7::16, 0::16>>)
    handler = box("hdlr", <<0::64, "vide", 0::96, "Video", 0>>)
    vmhd = box("vmhd", <<0, 1::24, 64::16, 1::16, 2::16, 3::16>>)

    stbl =
      box(
        "stbl",
        box("stsd", <<0::32, count::32, entries::binary>>) <>
          box("stts", <<0::32, 1::32, 2::32, 500::32>>) <>
          box("stsz", <<0::32, 100::32, 2::32>>) <>
          box("co64", <<0::32, 1::32, 0x100000001::64>>) <> box("stss", <<0::32, 1::32, 1::32>>)
      )

    box(
      "moov",
      mvhd <> box("trak", tkhd <> box("mdia", mdhd <> handler <> box("minf", vmhd <> stbl)))
    )
  end
end
