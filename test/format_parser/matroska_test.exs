defmodule FormatParser.MatroskaTest do
  use ExUnit.Case, async: true

  alias FormatParser.Video

  test "existing Matroska and WebM files retain their format and expose track metadata" do
    mkv = FormatParser.parse(File.read!("priv/test.mkv"))
    assert %Video{format: :mkv, width_px: 640, height_px: 360} = mkv
    assert mkv.intrinsics.info.duration_seconds == 13.346

    assert [
             %{
               codec_id: "V_MPEG4/ISO/AVC",
               codec_configuration: %{profile: 100, level: 30, nal_length_size: 4}
             } = avc
           ] = mkv.intrinsics.tracks

    assert_in_delta avc.default_frame_rate, 30_000 / 1001, 0.0001

    webm = FormatParser.parse(File.read!("priv/test.webm"))
    assert %Video{format: :webm, width_px: 480, height_px: 270} = webm
    assert webm.intrinsics.info.duration_seconds == 30.543

    assert [
             %{codec_id: "V_VP8"},
             %{
               codec_id: "A_VORBIS",
               audio: %{channels: 2, sampling_frequency: 48_000.0},
               codec_configuration: %{channels: 2, sample_rate_hz: 48_000}
             }
           ] = webm.intrinsics.tracks

    assert webm.intrinsics.complete
  end

  test "original VP9 and silent Opus fixture agrees with ffprobe" do
    assert %Video{format: :webm, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-vp9.webm"))

    assert m.info.title == "Synthetic blue"
    assert m.info.duration_seconds == 0.508

    assert [
             %{codec_id: "V_VP9"} = video,
             %{
               codec_id: "A_OPUS",
               audio: %{channels: 1},
               codec_configuration: %{pre_skip_samples: 312, input_sample_rate: 48_000}
             } = audio
           ] = m.tracks

    assert_in_delta video.default_frame_rate, 12, 0.0001
    assert audio.codec_delay_ns == 6_500_000
    assert audio.seek_preroll_ns == 80_000_000
    assert m.primary_video_track == 1
    assert [%{cue_time: 0, track_positions: [%{cue_track: 1}]}] = m.cues
    assert Enum.any?(m.tags, fn tag -> tag[:targets][:target_track_uids] == [audio.uid] end)
  end

  test "original H264/FLAC Matroska with chapters and attachment" do
    assert %Video{format: :mkv, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-h264.mkv"))

    assert m.info.duration_seconds == 0.5
    assert m.info.title == "Synthetic red"

    assert [
             %{codec_configuration: %{profile: 100, level: 10}, default_frame_rate: 8.0},
             %{
               codec_id: "A_FLAC",
               codec_configuration: %{
                 total_samples: 24_000,
                 sample_rate_hz: 48_000,
                 channels: 1,
                 bits_per_sample: 16
               }
             }
           ] = m.tracks

    assert [
             %{
               chapter_atoms: [
                 %{
                   start_ns: 0,
                   end_ns: 250_000_000,
                   chapter_displays: [%{chapter_title: "First"}]
                 },
                 %{
                   start_ns: 250_000_000,
                   end_ns: 500_000_000,
                   chapter_displays: [%{chapter_title: "Second"}]
                 }
               ]
             }
           ] = m.chapters

    assert [
             %{
               filename: "matroska-note.txt",
               media_type: "text/plain",
               attachment_data: %{size: 21, complete: true}
             }
           ] = m.attachments

    assert length(m.seek_entries) == 6
  end

  test "doctype may appear at any header offset, reserved and alien doctypes are not Matroska" do
    assert %Video{format: :webm} = FormatParser.parse(header("webm"))
    assert {:error, "Unknown"} = FormatParser.parse(header("not-matroska"))

    assert %Video{format: :mkv, intrinsics: %{complete: false}} =
             FormatParser.parse(<<0x1A45DFA3::32>>)
  end

  test "unknown sized segments and clusters stop at next level-one element, not media bytes" do
    cluster =
      <<0x1F43B675::32, 0xFF>> <>
        el(0xE7, <<0>>) <> el(0xA3, <<0x1654AE6B::32, 0xFF>>)

    info = el(0x1549A966, el(0x4489, <<12.5::float-32>>) <> el(0x2AD7B1, <<2_000_000::24>>))

    file =
      header("webm") <>
        <<0x18538067::32, 0xFF>> <> cluster <> info <> el(0x1654AE6B, visual(1, 1, 200))

    assert %Video{width_px: 200, height_px: 80, intrinsics: m} = FormatParser.parse(file)
    assert m.info.duration_seconds == 0.025
    assert m.complete

    assert [
             %{id: 0x1F43B675, declared_size: :unknown, size: n},
             %{id: 0x1549A966},
             %{id: 0x1654AE6B}
           ] = m.elements

    assert n == byte_size(cluster) - 5
  end

  test "selects default enabled visual track and extracts crop, HDR, projection and flags" do
    colour =
      el(
        0x55B0,
        el(0x55BB, <<9>>) <>
          el(0x55BC, <<1000::16>>) <>
          el(0x55D0, el(0x55D9, <<1000.0::float-64>>))
      )

    picture =
      el(
        0xE0,
        el(0xB0, <<128::16>>) <>
          el(0xBA, <<80>>) <>
          el(0x54CC, <<4>>) <>
          el(0x54DD, <<4>>) <> colour <> el(0x7670, el(0x7673, <<90.0::float-32>>))
      )

    chosen = el(0xAE, el(0xD7, <<2>>) <> el(0x83, <<1>>) <> el(0x88, <<1>>) <> picture)
    file = document(el(0x1654AE6B, visual(1, 0, 100) <> chosen))
    assert %Video{width_px: 128, height_px: 80, intrinsics: m} = FormatParser.parse(file)
    assert m.primary_video_track == 2

    assert [
             _,
             %{
               video: %{
                 display_width: 120,
                 display_height: 80,
                 colour: %{
                   primaries: 9,
                   max_cll: 1000,
                   mastering_metadata: %{luminance_max: 1000.0}
                 },
                 projection: %{projection_pose_yaw: 90.0}
               }
             }
           ] = m.tracks
  end

  test "nested and repeated tags and target UIDs are preserved in order" do
    simple =
      el(
        0x67C8,
        el(0x45A3, "ARTIST") <>
          el(0x4487, "Example") <>
          el(0x67C8, el(0x45A3, "ROLE") <> el(0x4487, "Author"))
      )

    targets = el(0x63C0, el(0x63C5, <<7>>) <> el(0x63C5, <<8>>))
    album = el(0x67C8, el(0x45A3, "ALBUM") <> el(0x4487, "Collection"))
    tags = el(0x1254C367, el(0x7373, targets <> simple <> simple <> album))

    assert %Video{
             intrinsics: %{
               tags: [
                 %{targets: %{target_track_uids: [7, 8]}, simple_tags: [first, second, third]}
               ]
             }
           } = FormatParser.parse(document(tags))

    expected = %{
      tag_name: "ARTIST",
      tag_string: "Example",
      simple_tags: [%{tag_name: "ROLE", tag_string: "Author"}]
    }

    assert ^expected = first
    assert ^expected = second
    assert %{tag_name: "ALBUM", tag_string: "Collection"} = third
  end

  test "truncated and hostile lengths, oversized fields and non-finite floats stay bounded" do
    raw = :binary.copy(<<42>>, 8000)
    track = el(0xAE, el(0x83, <<2>>) <> el(0x63A2, raw) <> el(0x536E, raw))

    info =
      el(
        0x1549A966,
        el(0x4489, <<0x7FEFFFFFFFFFFFFF::64>>) <> el(0x2AD7B1, <<0xFFFFFFFFFFFFFFFF::64>>)
      )

    file = document(info <> el(0x1654AE6B, track))

    assert %Video{
             intrinsics: %{
               info: %{duration_seconds: nil},
               tracks: [%{codec_private: %{size: 8000, prefix: prefix}} = result]
             }
           } = FormatParser.parse(file)

    assert byte_size(prefix) == 4096
    refute Map.has_key?(result, :name)

    valid = File.read!("priv/test-generated-vp9.webm")

    for n <- 4..byte_size(valid) do
      assert %Video{} = FormatParser.parse(binary_part(valid, 0, n))
    end

    malformed = header("webm") <> <<0x18538067::32, 0xFF, 0x1549A966::32, 0xFF>>
    assert %Video{intrinsics: %{complete: false}} = FormatParser.parse(malformed)

    deep = Enum.reduce(1..20, el(0x45A3, "TEST"), fn _, data -> el(0x67C8, data) end)

    assert %Video{intrinsics: %{complete: false}} =
             FormatParser.parse(document(el(0x1254C367, el(0x7373, deep))))
  end

  test "element limit bounds large directories; unknown complete size skips without copying payload" do
    body = :binary.copy(el(0xEC, <<>>), 20_001)

    assert %Video{intrinsics: %{complete: false, elements: entries}} =
             FormatParser.parse(document(body))

    assert length(entries) < 20_001
  end

  defp visual(number, default, width) do
    el(
      0xAE,
      el(0xD7, <<number>>) <>
        el(0x83, <<1>>) <>
        el(0x88, <<default>>) <>
        el(0xE0, el(0xB0, <<width::16>>) <> el(0xBA, <<80>>))
    )
  end

  defp header(doctype), do: el(0x1A45DFA3, el(0xEC, <<0, 0>>) <> el(0x4282, doctype))
  defp document(body), do: header("matroska") <> el(0x18538067, body)

  defp el(id, data) do
    size = byte_size(data)
    width = Enum.find(1..8, &(size < Integer.pow(2, 7 * &1) - 1))
    marker = Integer.pow(2, 7 * width)
    :binary.encode_unsigned(id) <> <<marker + size::unsigned-size(width * 8)>> <> data
  end
end
