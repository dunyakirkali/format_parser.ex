defmodule FormatParser.AVITest do
  use ExUnit.Case, async: true

  alias FormatParser.Video

  test "existing AVI matches ffprobe stream geometry and timing" do
    assert %Video{format: :avi, width_px: 480, height_px: 270, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test.avi"))

    assert m.main_header.total_frames == 901
    assert m.main_header.has_index
    assert m.main_header.interleaved
    assert m.complete
    assert m.primary_video_stream == 0

    assert [
             %{
               handler: "H264",
               length: 901,
               samples_per_second: 30.0,
               format: %{compression_fourcc: "H264"},
               video_properties: %{aspect_ratio: {16, 9}}
             },
             %{
               type: "auds",
               length: 1435,
               format: %{codec: :aac, channels: 2, sample_rate_hz: 48_000}
             }
           ] = m.streams

    assert_in_delta m.duration_seconds, 30.613333, 0.000001

    assert [%{kind: :legacy, available_count: 2336, entries_complete: false, entries: entries}] =
             m.indexes

    assert length(entries) == 256
    assert [%{id: "ISFT", value: "Lavf57.19.100"}] = m.info_tags
  end

  test "original uncompressed RGB and PCM file matches ffprobe and INFO metadata" do
    assert %Video{format: :avi, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-raw.avi"))

    assert m.duration_seconds == 0.5

    assert [
             %{
               length: 5,
               samples_per_second: 10.0,
               format: %{compression: :rgb, top_down: true, height: 48, bits_per_pixel: 24}
             },
             %{
               length: 4000,
               sample_size: 2,
               format: %{codec: :pcm, channels: 1, sample_rate_hz: 8000, bits_per_sample: 16}
             }
           ] = m.streams

    assert [
             %{id: "IART", value: "Test author"},
             %{id: "INAM", value: "Synthetic green"},
             %{id: "ISFT"}
           ] = m.info_tags

    assert [%{kind: :legacy, available_count: 9, entries_complete: true, entries: entries}] =
             m.indexes

    assert Enum.count(entries, &(&1.chunk_id == "00dc")) == 5
    assert m.complete
  end

  test "original MJPEG and silent MP3 AVI preserves codec extras and frame timing" do
    assert %Video{format: :avi, width_px: 64, height_px: 48, intrinsics: m} =
             FormatParser.parse(File.read!("priv/test-generated-mjpeg.avi"))

    assert m.duration_seconds == 0.625

    assert [
             %{
               handler: "MJPG",
               length: 5,
               samples_per_second: 8.0,
               format: %{compression_fourcc: "MJPG"}
             },
             %{
               length: 21,
               format: %{
                 codec: :mp3,
                 channels: 1,
                 sample_rate_hz: 44_100,
                 extra_size: 12,
                 extra_complete: true
               }
             }
           ] = m.streams

    assert [%{id: "INAM", value: "Synthetic yellow"}, %{id: "ISFT"}] = m.info_tags
    assert [%{available_count: 26, entries_complete: true}] = m.indexes
  end

  test "OpenDML AVIX retains indexes inside movi and rec lists; declared full frame count drives duration" do
    super =
      index(
        4,
        1,
        0,
        1,
        "00dc",
        <<0::96>>,
        <<0x100000004::little-64, 40::little-32, 20::little-32>>
      )

    fields =
      index(
        3,
        1,
        1,
        1,
        "00dc",
        <<0x100000000::little-64, 0::32>>,
        <<12::little-32, 0x80000042::little-32, 25::little-32>>
      )

    standard =
      index(2, 0, 1, 1, "01wb", <<100::little-64, 0::32>>, <<16::little-32, 64::little-32>>)

    strl =
      list("strl", chunk("strh", stream_header("vids", 1, 25, 0, 10)) <> chunk("indx", super))

    hdrl =
      list(
        "hdrl",
        chunk("avih", main_header(40_000, 10, 64, 48)) <>
          strl <> list("odml", chunk("dmlh", <<50::little-32, 0::96>>))
      )

    movi = list("movi", chunk("00dc", <<0, 1, 2>>) <> list("rec ", chunk("ix00", fields)))
    avix = riff("AVIX", list("movi", chunk("01wb", <<0, 1>>) <> chunk("ix01", standard)))
    file = riff("AVI ", hdrl <> movi) <> avix

    assert %Video{width_px: 64, height_px: 48, intrinsics: m} = FormatParser.parse(file)
    assert m.open_dml and m.complete
    assert m.open_dml_total_frames == 50
    assert m.duration_seconds == 2.0
    assert [%{type: "AVI "}, %{type: "AVIX"}] = m.segments

    assert [
             %{kind: :super, index_subtype: 1, entries: [%{offset: 0x100000004, duration: 20}]},
             %{
               kind: :field,
               base_offset: 0x100000000,
               entries: [%{offset: 12, size: 66, keyframe: false, second_field_offset: 25}]
             },
             %{kind: :standard, entries: [%{offset: 16, size: 64, keyframe: true}]}
           ] = m.indexes
  end

  test "index data timecode and film transfer records are bounded metadata" do
    timecode = <<25::little-16, 32_768::little-16, -100::little-signed-32>>

    tcdl =
      index(
        6,
        0,
        0x80,
        1,
        "tcdl",
        <<0::96>>,
        <<10::little-64, timecode::binary, 5::little-32, 0x321::little-32>>
      )

    time = index(3, 0, 0x80, 1, "time", <<0::96>>, <<timecode::binary, 4::little-32>>)

    film =
      index(
        4,
        0,
        0x80,
        1,
        "film",
        <<0::96>>,
        <<1::little-32, 24::little-32, 0::128, "synthetic log">>
      )

    file =
      riff(
        "AVI ",
        list("movi", chunk("00ix", tcdl) <> chunk("01ix", time) <> chunk("02ix", film))
      )

    assert %Video{
             intrinsics: %{
               indexes: [
                 %{
                   kind: :timecode_discontinuities,
                   entries: [
                     %{
                       tick: 10,
                       timecode: %{rate_code: 25, fractional_frame: 0.5, frame: -100},
                       user_data: 5
                     }
                   ]
                 },
                 %{kind: :timecode_stream, entries: [%{timecode: %{frame: -100}, user_data: 4}]},
                 %{kind: :film_transfer_log, log_type: 1, raw: %{prefix: "synthetic log"}}
               ]
             }
           } = FormatParser.parse(file)
  end

  test "DIB palette, WAVE extensible channel mask, stream names and repeated INFO are parsed" do
    pal =
      <<40::little-32, 32::little-signed-32, -20::little-signed-32, 1::little-16, 1::little-16,
        0::little-32, 0::32, 0::32, 0::32, 2::little-32, 0::32, 0, 0, 255, 0, 255, 0, 0, 0>>

    video =
      list(
        "strl",
        chunk("strh", stream_header("vids", 1, 10, 0, 5)) <>
          chunk("strf", pal) <> chunk("strn", "Palette\0") <> chunk("strd", <<0, 1, 2>>)
      )

    wav =
      <<0xFFFE::little-16, 2::little-16, 48_000::little-32, 192_000::little-32, 4::little-16,
        16::little-16, 22::little-16, 16::little-16, 3::little-32, 1::little-32, 0, 0, 0x10, 0,
        0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71>>

    audio =
      list(
        "strl",
        chunk("strh", stream_header("auds", 1, 48_000, 0, 24_000)) <> chunk("strf", wav)
      )

    info = list("INFO", chunk("INAM", "One") <> chunk("INAM", "Two\0"))

    file =
      riff(
        "AVI ",
        list("hdrl", video <> audio <> chunk("IDIT", "Test date\0")) <>
          chunk("CSET", <<1252::little-16, 0::little-16, 0::little-16, 0::little-16>>) <> info
      )

    assert %Video{width_px: 32, height_px: 20, intrinsics: m} = FormatParser.parse(file)

    assert [
             %{
               name: "Palette",
               codec_data: %{prefix: <<0, 1, 2>>},
               format: %{
                 palette_complete: true,
                 palette: [%{red: 255, blue: 0}, %{red: 0, blue: 255}]
               }
             },
             %{format: %{codec: :pcm, channel_mask: 3, valid_bits_per_sample: 16}}
           ] = m.streams

    assert [%{id: "INAM", value: "One"}, %{id: "INAM", value: "Two"}] = m.info_tags
    assert m.character_set.codepage == 1252
    assert m.recording_datetime == "Test date"
  end

  test "invalid lengths and incomplete index records remain partial; no phantom data from media" do
    valid = chunk("avih", main_header(40_000, 10, 64, 48))
    incomplete = <<"strf", 0xFFFFFFFF::little-32, 0, 1>>
    file = riff("AVI ", list("hdrl", valid <> incomplete))
    assert %Video{width_px: 64, intrinsics: %{complete: false}} = FormatParser.parse(file)

    idx = index(2, 0, 1, 0xFFFFFFFF, "00dc", <<0::96>>, <<12::little-32, 34::little-32>>)
    movi = list("movi", chunk("00dc", chunk("ix99", idx)) <> chunk("ix00", idx))

    assert %Video{
             intrinsics: %{indexes: [%{id: "ix00", available_count: 1, entries_complete: false}]}
           } =
             FormatParser.parse(riff("AVI ", movi))

    bad = riff("AVI ", chunk("JUNK", <<1>>)) |> binary_part(0, 21)
    assert %Video{intrinsics: %{complete: false}} = FormatParser.parse(bad)

    assert %Video{intrinsics: %{complete: false}} =
             FormatParser.parse(<<"RIFF", 0::little-32, "AVI ">>)

    assert {:error, "Unknown"} = FormatParser.parse(<<"RIFF", 4::little-32, "AVIX">>)
  end

  test "resource limits and prefixes of real files do not crash; metadata after media cap survives" do
    data = :binary.copy(chunk("00dc", <<>>), 100_001)
    file = riff("AVI ", list("movi", data) <> list("INFO", chunk("INAM", "After media")))

    assert %Video{intrinsics: %{complete: false, info_tags: [%{value: "After media"}]}} =
             FormatParser.parse(file)

    excessive = :binary.copy(chunk("JUNK", <<>>), 8192)
    assert %Video{intrinsics: %{complete: false}} = FormatParser.parse(riff("AVI ", excessive))
    deep = Enum.reduce(1..20, chunk("JUNK", <<>>), fn _, body -> list("hdrl", body) end)
    assert %Video{intrinsics: %{complete: false}} = FormatParser.parse(riff("AVI ", deep))

    valid = File.read!("priv/test-generated-mjpeg.avi")

    for n <- 12..byte_size(valid)//79 do
      assert %Video{} = FormatParser.parse(binary_part(valid, 0, n))
    end
  end

  defp chunk(id, body),
    do:
      id <> <<byte_size(body)::little-32>> <> body <> :binary.copy(<<0>>, rem(byte_size(body), 2))

  defp list(type, body), do: chunk("LIST", type <> body)
  defp riff(type, body), do: chunk("RIFF", type <> body)

  defp main_header(micros, frames, w, h),
    do:
      <<micros::little-32, 0::32, 0::32, 0x10::little-32, frames::little-32, 0::32, 1::little-32,
        0::32, w::little-32, h::little-32, 0::128>>

  defp stream_header(type, scale, rate, start, length),
    do:
      <<type::binary-size(4), "TEST", 0::32, 0::16, 0::16, 0::32, scale::little-32,
        rate::little-32, start::little-32, length::little-32, 0::32, 0xFFFFFFFF::little-32, 0::32,
        0::64>>

  defp index(longs, subtype, type, count, id, header, data),
    do:
      <<longs::little-16, subtype, type, count::little-32, id::binary-size(4),
        header::binary-size(12), data::binary>>
end
