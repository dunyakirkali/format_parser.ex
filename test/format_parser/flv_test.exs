defmodule FormatParser.FLVTest do
  use ExUnit.Case, async: true

  alias FormatParser.Video
  alias FormatParser.Video.FLVAMF

  test "existing VP6/MP3 fixture exposes independently observed metadata" do
    assert %Video{format: :flv, width_px: 360, height_px: 288, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test.flv"))

    assert m.duration_seconds == 6.0
    assert m.duration_source == :on_metadata
    assert m.tag_counts == %{script: 1, audio: 233, video: 2}
    assert [audio, video] = m.tracks

    assert %{
             codec: :mp3,
             coded_packet_count: 233,
             effective_sample_rate_hz: 44_100,
             effective_channels: 2
           } = audio

    assert %{codec: :vp6, coded_packet_count: 2, declared_frame_rate: 10.0} = video
    assert m.complete and m.metadata_complete
  end

  test "original legacy Sorenson and silent MP3 fixture matches ffprobe and declared/observed keyframes" do
    assert %Video{format: :flv, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-flv1.flv"))

    assert m.duration_seconds == 0.525
    assert m.metadata["title"] == "Synthetic blue"

    assert [
             %{codec: :mp3, effective_channels: 1, coded_packet_count: 21},
             %{
               codec: :sorenson_h263,
               coded_packet_count: 6,
               geometry: %{width_px: 64, height_px: 48}
             }
           ] = m.tracks

    assert %{
             declared_time_count: 1,
             declared_position_count: 1,
             complete: true,
             records: [%{time_seconds: 0.025}]
           } = m.declared_keyframes

    assert [%{track_id: 0, presentation_time_ms: 25}] = m.keyframes
    assert m.observed_keyframe_count == 1
  end

  test "AVC/AAC sequence headers, signed composition offsets and exact coded packet count" do
    assert %Video{format: :flv, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-avc-aac.flv"))

    assert m.duration_seconds == 0.667

    assert [
             %{
               codec: :avc,
               coded_packet_count: 6,
               counts: %{sequence_start: 1, sequence_end: 1},
               configurations: [
                 %{
                   value: %{
                     profile: 100,
                     level: 10,
                     nal_length_size: 4,
                     geometry: %{width_px: 64, height_px: 48}
                   }
                 }
               ]
             },
             %{
               codec: :aac,
               effective_sample_rate_hz: 48_000,
               effective_channels: 1,
               coded_packet_count: 25,
               configurations: [%{value: %{audio_object_type: 2, channels: 1}}]
             }
           ] = m.tracks

    assert Enum.any?(m.tags, fn t ->
             Enum.any?(
               t[:media] || [],
               &(&1[:composition_time_ms] > 0 and is_integer(&1[:composition_time_ms]))
             )
           end)

    assert m.observed_keyframe_count == 1
    assert m.complete and m.metadata_complete
  end

  test "AVC coded and cropped dimensions without onMetaData match ffprobe" do
    assert %Video{format: :flv, width_px: 62, height_px: 46, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-cropped-avc.flv"))

    assert m.metadata == %{}

    assert [
             %{
               codec: :avc,
               geometry: %{
                 coded_width_px: 64,
                 coded_height_px: 48,
                 width_px: 62,
                 height_px: 46,
                 crop_right_px: 2,
                 crop_bottom_px: 2
               }
             }
           ] = m.tracks

    assert m.duration_source == :observed_presentation_end
  end

  test "original enhanced HEVC and Opus fixture matches ffprobe without reconstructing frames" do
    assert %Video{format: :flv, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-hevc-opus.flv"))

    assert m.duration_seconds == 0.751

    assert [
             %{
               enhanced: true,
               codec: :hevc,
               coded_packet_count: 4,
               geometry: %{width_px: 64, height_px: 48},
               configurations: [%{value: %{profile: 1, arrays_complete: true}}]
             },
             %{
               enhanced: true,
               codec: :opus,
               coded_packet_count: 26,
               effective_channels: 1,
               effective_sample_rate_hz: 48_000,
               configurations: [%{value: %{mapping_family: 0, pre_skip_samples: 312}}]
             }
           ] = m.tracks

    assert m.complete and m.metadata_complete
  end

  test "AMF object, ECMA approximate count, ordered duplicate names, typed object, date, XML and references are inert" do
    metadata =
      ecma(99, [
        {"width", number(200.0)},
        {"width", number(220.0)},
        {"height", number(100.0)},
        {"duration", number(2.0)},
        {"boolean", <<1, 1>>},
        {"nothing", <<5>>},
        {"ref", <<7, 0::16>>},
        {"date", <<11, 0.0::float-64, 0::signed-16>>},
        {"typed", <<16, 5::16, "Class", property("v", number(1.0))::binary, 0::16, 9>>},
        {"xml", <<15, 4::32, "<x/>">>},
        {"long", <<12, 3::32, "abc">>}
      ])

    file =
      flv([
        tag(18, 0, string("@setDataFrame") <> string("onMetaData") <> metadata),
        tag(18, 500, string("onCuePoint") <> obj([{"name", string("Cue")}]))
      ])

    assert %Video{width_px: 220, height_px: 100, intrinsics: m} = FormatParser.parse(file)
    assert m.duration_seconds == 2.0
    assert m.metadata["width"] == 220.0
    assert m.metadata["ref"] == %{kind: :reference, index: 0}

    assert m.metadata["date"] == %{
             kind: :date,
             milliseconds_since_epoch: 0.0,
             timezone_offset_minutes: 0
           }

    assert %{kind: :typed_object, class: "Class", properties: [{"v", 1.0}]} = m.metadata["typed"]
    assert m.metadata["xml"] == %{kind: :xml, value: "<x/>"}
    assert m.metadata["long"] == "abc"
    assert m.metadata["boolean"] == true
    assert Map.has_key?(m.metadata, "nothing")

    assert [
             %{
               name: "onMetaData",
               values: [
                 _,
                 _,
                 %{declared_count: 99, properties: [{"width", 200.0}, {"width", 220.0} | _]}
               ]
             },
             %{name: "onCuePoint"}
           ] = m.scripts

    assert m.metadata_complete
  end

  test "enhanced shared-codec multitrack, per-track metadata, one-track form and modifiers" do
    asc_stereo = <<2::5, 3::4, 2::4, 0::3>>
    asc_mono = <<2::5, 3::4, 1::4, 0::3>>

    sequence =
      <<0x95, 1::4, 0::4, "mp4a", 0, 2::24, asc_stereo::binary, 3, 2::24, asc_mono::binary>>

    coded = <<0x95, 1::4, 1::4, "mp4a", 0, 1::24, 0, 3, 1::24, 0>>

    data =
      string("onMetaData") <>
        obj([
          {"audioTrackIdInfoMap",
           obj([{"3", obj([{"channels", number(1.0)}, {"language", string("eng")}])}])},
          {"videoTrackIdInfoMap",
           obj([{"7", obj([{"width", number(128.0)}, {"height", number(96.0)}])}])}
        ])

    # ModEx 3-byte nanosecond offset, then enhanced one-track AV1 sequence.
    av1 = <<0x81, 0, 0x0C, 0>>
    modex = <<1::1, 1::3, 7::4, 2, 123::24, 0::4, 6::4, 0::4, 0::4, "av01", 7, av1::binary>>
    video = <<1::1, 1::3, 6::4, 0::4, 3::4, "av01", 7, 0>>

    packet_meta =
      <<1::1, 0::3, 6::4, 0::4, 4::4, "av01", 7,
        string("colorInfo") <> obj([{"value", number(9.0)}])::binary>>

    file =
      flv([
        tag(18, 0, data),
        tag(8, 0, sequence),
        tag(8, 10, coded),
        tag(9, 0, modex),
        tag(9, 20, video),
        tag(9, 20, packet_meta)
      ])

    assert %Video{width_px: 128, height_px: 96, intrinsics: m} = FormatParser.parse(file)

    assert [
             %{track_id: 0, effective_channels: 2, coded_packet_count: 1},
             %{
               track_id: 3,
               effective_channels: 1,
               coded_packet_count: 1,
               metadata: %{"language" => "eng"}
             },
             %{
               track_id: 7,
               codec: :av1,
               coded_packet_count: 1,
               timestamp_offset_ns: 123,
               configurations: [%{value: %{version: 1, profile: 0}}]
             }
           ] = m.tracks

    assert [%{name: "onMetaData"}, %{name: "colorInfo", track_id: 7}] = m.scripts
    assert m.duration_source == :observed_presentation_end
    assert m.duration_seconds == 0.02
    assert m.complete and m.metadata_complete
  end

  test "enhanced many-codec tracks, multichannel layout, varying codec and signed CTS" do
    opus = <<"OpusHead", 1, 2, 312::little-16, 48_000::little-32, 0::little-signed-16, 0>>
    # All records use their own FourCC. A later AAC config must not leak into another codec.
    configs =
      <<0x95, 2::4, 0::4, "Opus", 0, byte_size(opus)::24, opus::binary, "mp4a", 1, 2::24, 0x11,
        0x88>>

    channel = <<0x95, 0::4, 4::4, "Opus", 0, 1, 2, 3::32>>
    coded = <<1::1, 1::3, 1::4, "hvc1", -12::signed-24, 0>>
    file = flv([tag(8, 0, configs), tag(8, 0, channel), tag(9, 100, coded)])
    assert %Video{intrinsics: m} = FormatParser.parse(file)

    assert [
             %{
               track_id: 0,
               codec: :opus,
               channel_configuration: %{channel_order: :native, channel_mask: 3}
             },
             %{track_id: 1, codec: :aac, effective_channels: 1},
             %{codec: :hevc, minimum_pts_ms: 88, maximum_pts_ms: 88}
           ] = m.tracks

    assert [%{timestamp_ms: 100, presentation_time_ms: 88}] = m.keyframes
    assert %{media: [%{composition_time_ms: -12}]} = List.last(m.tags)
  end

  test "configuration changes retain both codecs without reusing stale AAC format for Opus" do
    aac = <<0x90, "mp4a", 0x11, 0x88>>
    opus = <<0x91, "Opus", 0>>

    assert %Video{
             intrinsics: %{
               tracks: [
                 %{
                   codec: :opus,
                   codecs: [%{codec: :aac}, %{codec: :opus}],
                   effective_sample_rate_hz: nil,
                   effective_channels: nil
                 }
               ]
             }
           } = FormatParser.parse(flv([tag(8, 0, aac), tag(8, 1, opus)]))

    assert %Video{
             intrinsics: %{metadata_complete: false, tracks: [%{configurations_complete: false}]}
           } =
             FormatParser.parse(flv([tag(8, 0, <<0xAF, 0, 1>>)]))
  end

  test "header extension, timestamp extension, filtered contents and invalid back pointers" do
    data = tag(9, 0x01000005, <<0x13, 0::4, 40::12, 0::4, 20::12>>)
    filtered = tag(18, 0, <<0xFF, 1, 2>>, true)
    bad = tag(8, 0, <<0x2F, 0>>) |> binary_part(0, 13) |> Kernel.<>(<<1::32>>)
    file = <<"FLV", 1, 5, 11::32, 7, 8, 0::32, data::binary, filtered::binary, bad::binary>>
    assert %Video{width_px: 40, height_px: 20, intrinsics: m} = FormatParser.parse(file)
    assert m.header.extension.prefix == <<7, 8>>
    assert m.encrypted_tag_count == 1
    assert m.maximum_timestamp_ms == 0x01000005
    assert m.scripts == []
    assert not m.complete
    assert {:invalid_previous_tag_size, _} = List.last(m.warnings)
  end

  test "truncation, unsupported AMF, invalid lengths and bounded tag inventories" do
    valid = File.read!("priv/test-generated-avc-aac.flv")

    for n <- 4..byte_size(valid) do
      assert %Video{format: :flv} = FormatParser.parse(binary_part(valid, 0, n))
    end

    assert {:error, "Unknown"} = FormatParser.parse(<<"FLV", 2, 0, 0::32>>)

    assert %Video{intrinsics: %{complete: false}} =
             FormatParser.parse(<<"FLV", 1, 0, 0xFFFFFFFF::32>>)

    file =
      flv([
        tag(18, 0, string("onMetaData") <> obj([{"width", number(100.0)}, {"bad", <<17, 0>>}])),
        tag(9, 1, <<1::1, 1::3, 6::4, 2::4, 0::4, "hvc1", 0, 0xFFFFFF::24, 0>>)
      ])

    assert %Video{width_px: 100, intrinsics: %{complete: true, metadata_complete: false}} =
             FormatParser.parse(file)

    deep = Enum.reduce(1..20, number(0.0), fn _, inner -> obj([{"next", inner}]) end)
    refute FLVAMF.read(deep).complete
    refute FLVAMF.read(<<10, 0xFFFFFFFF::32, 5>>).complete

    assert %{values: [%{kind: :non_finite}], complete: true} =
             FLVAMF.read(<<0, 0x7FF8000000000000::64>>)

    tags = List.duplicate(tag(15, 0, <<>>), 4100)

    assert %Video{
             intrinsics: %{
               tag_count: 4100,
               tag_inventory_complete: false,
               complete: true,
               tags: inventory
             }
           } =
             FormatParser.parse(flv(tags))

    assert length(inventory) == 4096
    many = List.duplicate(tag(15, 0, <<>>), 100_001)

    assert %Video{intrinsics: %{tag_count: 100_000, complete: false}} =
             FormatParser.parse(flv(many))
  end

  defp flv(tags), do: <<"FLV", 1, 5, 9::32, 0::32, IO.iodata_to_binary(tags)::binary>>

  defp tag(type, time, payload, filter \\ false) do
    <<time_high, time_low::24>> = <<time::32>>

    <<0::2, if(filter, do: 1, else: 0)::1, type::5, byte_size(payload)::24, time_low::24,
      time_high, 0::24, payload::binary, 11 + byte_size(payload)::32>>
  end

  defp number(n), do: <<0, n::float-64>>
  defp string(s), do: <<2, byte_size(s)::16, s::binary>>
  defp property(key, value), do: <<byte_size(key)::16, key::binary, value::binary>>

  defp obj(properties),
    do:
      <<3, IO.iodata_to_binary(Enum.map(properties, fn {k, v} -> property(k, v) end))::binary,
        0::16, 9>>

  defp ecma(count, properties),
    do:
      <<8, count::32,
        IO.iodata_to_binary(Enum.map(properties, fn {k, v} -> property(k, v) end))::binary, 0::16,
        9>>
end
