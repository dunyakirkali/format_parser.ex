defmodule FormatParser.OggTest do
  use ExUnit.Case, async: true

  alias FormatParser.Audio

  defp page(serial, sequence, flags, granule, lacing, body) do
    table = :erlang.list_to_binary(lacing)

    <<"OggS", 0, flags, granule::little-signed-64, serial::little-32, sequence::little-32,
      0x12345678::little-32, length(lacing), table::binary, body::binary>>
  end

  defp packets(serial, sequence, flags, granule, packets) do
    lacing =
      Enum.flat_map(packets, fn packet ->
        List.duplicate(255, div(byte_size(packet), 255)) ++ [rem(byte_size(packet), 255)]
      end)

    page(serial, sequence, flags, granule, lacing, IO.iodata_to_binary(packets))
  end

  defp vorbis_id do
    <<1, "vorbis", 0::little-32, 2, 44_100::little-32, -1::little-signed-32,
      128_000::little-signed-32, -1::little-signed-32, 11::4, 8::4, 1>>
  end

  defp opus_id(channels \\ 2, family \\ 0, mapping \\ <<>>) do
    <<"OpusHead", 1, channels, 312::little-16, 44_100::little-32, -256::little-signed-16, family,
      mapping::binary>>
  end

  defp le(data), do: <<byte_size(data)::little-32, data::binary>>

  defp comments(fields) do
    IO.iodata_to_binary([le("Encoder"), <<length(fields)::little-32>> | Enum.map(fields, &le/1)])
  end

  defp opus_tags(fields), do: "OpusTags" <> comments(fields)
  defp vorbis_tags(fields), do: <<3, "vorbis">> <> comments(fields) <> <<1>>
  defp setup, do: <<5, "vorbis", 0>>

  defp flac_block(type, last, data), do: <<last::1, type::7, byte_size(data)::24, data::binary>>

  defp flac_info do
    <<1024::16, 1024::16, 0::24, 0::24, 48_000::20, 1::3, 15::5, 96_000::36, 0::128>>
  end

  test "existing Vorbis fixture matches ffprobe and packet inventory" do
    data = File.read!("priv/test.ogg")

    assert %Audio{format: :vorbis, sample_rate_hz: 44_100, num_audio_channels: 2} =
             result = FormatParser.parse(data)

    meta = result.intrinsics
    assert meta.vorbis_version == 0
    assert meta.block_size_small == 256
    assert meta.block_size_large == 2048
    assert meta.bitrate_nominal == 64_000
    assert meta.comments.vendor =~ "Xiph.Org"
    assert_in_delta meta.duration_seconds, 26.188594, 0.000001
    assert meta.ogg.page_count == 48
    assert meta.ogg.parsed_bytes == byte_size(data)

    assert [%{packet_count: 1483, complete: true, warnings: [], last_granule: 1_154_917}] =
             meta.ogg.streams

    # Independent Ogg page-header walk (27 byte header + lacing table + payload).
    assert Enum.map(meta.ogg.pages, & &1.offset) == [
             0,
             58,
             3909,
             8154,
             12_365,
             16_596,
             20_756,
             25_003,
             29_218,
             33_408,
             37_602,
             41_896,
             46_227,
             50_460,
             54_625,
             58_915,
             63_085,
             67_302,
             71_550,
             75_768,
             80_037,
             84_275,
             88_489,
             92_666,
             96_894,
             101_125,
             105_394,
             109_625,
             113_904,
             118_209,
             122_427,
             126_598,
             130_935,
             135_212,
             139_418,
             143_605,
             147_754,
             152_006,
             156_202,
             160_441,
             164_680,
             168_871,
             173_042,
             177_211,
             181_439,
             185_648,
             189_961,
             194_161
           ]
  end

  test "existing Opus fixture uses 48 kHz timeline and subtracts pre-skip" do
    data = File.read!("priv/test.opus")

    assert %Audio{format: :opus, sample_rate_hz: 48_000, num_audio_channels: 2} =
             result = FormatParser.parse(data)

    m = result.intrinsics
    assert m.input_sample_rate_hz == 48_000
    assert m.pre_skip == 312
    assert m.output_gain == 0
    assert m.mapping_family == 0
    assert m.channel_mapping == [0, 1]
    assert m.tags["ENCODER"] == ["Lavc57.107.100 libopus"]
    assert m.ogg.page_count == 108

    assert [%{opus_initial_offset: 0, last_granule: 5_077_414, complete: true, warnings: []}] =
             m.ogg.streams

    assert_in_delta m.duration_seconds, (5_077_414 - 312) / 48_000, 0.000001
  end

  test "real Ogg FLAC fixture generated from 100 ms of silence" do
    result = FormatParser.parse(File.read!("priv/test.oggflac"))
    assert %Audio{format: :oggflac, sample_rate_hz: 44_100, num_audio_channels: 1} = result
    meta = result.intrinsics
    assert meta.mapping_major == 1
    assert meta.mapping_minor == 0
    assert meta.declared_header_packets == 1
    assert meta.bits_per_sample == 16
    assert meta.tags["TITLE"] == ["Synthetic silence"]
    assert meta.metadata_complete
    assert meta.metadata_offset_space == :reconstructed_flac
    assert meta.duration_seconds == 0.1
    assert meta.duration_source == :granule
    assert meta.ogg.complete
  end

  test "reassembles split tags over pages and handles multiple packets on one page" do
    tags = vorbis_tags(["TITLE=" <> String.duplicate("x", 300), "Artist=One", "ARTIST=Two"])
    prefix = binary_part(tags, 0, 255)
    tail = binary_part(tags, 255, byte_size(tags) - 255)

    data =
      packets(100, 0, 2, 0, [vorbis_id()]) <>
        page(100, 1, 0, -1, [255], prefix) <>
        packets(100, 2, 1, 0, [tail, setup()]) <>
        packets(100, 3, 4, 44_100, [<<0, 0>>])

    m = FormatParser.parse(data).intrinsics
    assert m.tags["ARTIST"] == ["One", "Two"]
    assert m.tags["TITLE"] == [String.duplicate("x", 300)]
    assert m.duration_seconds == 1.0
    assert m.comments.framing_bit
    assert [%{packet_count: 4, header_packets: [_, second, third], warnings: []}] = m.ogg.streams
    assert second.size == byte_size(tags)
    assert second.first_page_offset == 58
    assert third.first_page_offset == 341
    assert Enum.at(m.ogg.pages, 1).offset == 58
    assert Enum.at(m.ogg.pages, 2).offset == 341
    assert Enum.at(m.ogg.pages, 1).granule_position == nil
    assert Enum.at(m.ogg.pages, 2).continued
    assert Enum.at(m.ogg.pages, 2).checksum == 0x12345678
  end

  test "a packet exactly 255 bytes terminates with zero lacing" do
    header = opus_tags(["A=" <> String.duplicate("z", 255 - 8 - 4 - 7 - 4 - 4 - 2)])
    assert byte_size(header) == 255

    data =
      packets(1, 0, 2, 0, [opus_id()]) <>
        page(1, 1, 0, -1, [255], header) <>
        page(1, 2, 1, 0, [0], <<>>) <>
        packets(1, 3, 4, 960, [<<0xF8, 0>>])

    m = FormatParser.parse(data).intrinsics
    assert m.tags["A"] == [String.duplicate("z", 226)]
    assert [%{header_packets: [_, %{size: 255}], packet_count: 3, warnings: []}] = m.ogg.streams
  end

  test "Opus mapping, signed gain, input rate, initial timeline offset and end trim" do
    data =
      packets(1, 0, 2, 0, [opus_id(6, 1, <<4, 2, 0, 4, 1, 2, 3, 5>>)]) <>
        packets(1, 1, 0, 0, [opus_tags(["TITLE=surround", "R128_TRACK_GAIN=-256"])]) <>
        packets(1, 2, 0, 2400, [<<0xF8, 0>>, <<0xF8, 0>>]) <>
        packets(1, 3, 4, 3360, [<<0xF8, 0>>])

    result = FormatParser.parse(data)
    assert result.sample_rate_hz == 48_000
    assert result.num_audio_channels == 6
    m = result.intrinsics
    assert m.input_sample_rate_hz == 44_100
    assert m.output_gain == -256
    assert m.output_gain_db == -1.0
    assert m.stream_count == 4 and m.coupled_count == 2
    assert m.channel_mapping == [0, 4, 1, 2, 3, 5]
    assert m.tags["R128_TRACK_GAIN"] == ["-256"]
    assert [%{opus_initial_offset: 480}] = m.ogg.streams
    assert_in_delta m.duration_seconds, (3360 - 480 - 312) / 48_000, 0.000001
  end

  test "Opus ambisonic family 3 preserves the signed Q15 matrix" do
    id =
      opus_id(
        3,
        3,
        <<1, 1, 32_767::little-signed-16, -100::little-signed-16, 0::little-signed-16,
          0::little-signed-16, 500::little-signed-16, 32_767::little-signed-16>>
      )

    data =
      packets(3, 0, 2, 0, [id]) <>
        packets(3, 1, 0, 0, [opus_tags([])]) <>
        packets(3, 2, 4, 960, [<<0xF8>>])

    m = FormatParser.parse(data).intrinsics
    assert m.matrix_rows == 3 and m.matrix_columns == 2
    assert m.demixing_matrix_q15 == [32_767, -100, 0, 0, 500, 32_767]
  end

  test "unknown Opus family retains extension rather than guessing mapping" do
    data =
      packets(3, 0, 2, 0, [opus_id(3, 99, <<1, 2, 3>>)]) <>
        packets(3, 1, 0, 0, [opus_tags([])])

    m = FormatParser.parse(data).intrinsics
    assert m.mapping_extension == <<1, 2, 3>>
    refute Map.has_key?(m, :channel_mapping)
    assert [%{warnings: warnings}] = m.ogg.streams
    assert :unknown_opus_mapping_family in warnings
  end

  test "base64 picture tag is decoded as metadata and is never dereferenced" do
    mime = "-->"
    uri = "https://example.invalid/cover.png"

    block =
      <<3::32, byte_size(mime)::32, mime::binary, 0::32, 0::32, 0::32, 0::32, 0::32,
        byte_size(uri)::32, uri::binary>>

    tags =
      opus_tags([
        "METADATA_BLOCK_PICTURE=" <> Base.encode64(block),
        "METADATA_BLOCK_PICTURE=not_base64"
      ])

    data = packets(1, 0, 2, 0, [opus_id()]) <> packets(1, 1, 0, 0, [tags])
    assert [picture, invalid] = FormatParser.parse(data).intrinsics.pictures
    assert picture.picture_kind == :front_cover
    assert picture.uri == uri
    assert picture.offset_space == :decoded_tag
    assert invalid.warnings == [:invalid_picture_tag]
  end

  test "Ogg FLAC mapping reuses native metadata, including a split comment packet" do
    id = <<0x7F, "FLAC", 1, 0, 0::16, "fLaC">> <> flac_block(0, 0, flac_info())
    tags = flac_block(4, 0, comments(["TITLE=" <> String.duplicate("z", 270)]))
    partial = binary_part(tags, 0, 255)
    tail = binary_part(tags, 255, byte_size(tags) - 255)

    data =
      packets(1, 0, 2, 0, [id]) <>
        page(1, 1, 0, -1, [255], partial) <>
        packets(1, 2, 1, 0, [tail, flac_block(2, 1, "app1abc")]) <>
        packets(1, 3, 4, 96_000, [<<255, 248>>])

    result = FormatParser.parse(data)
    assert %Audio{format: :oggflac, sample_rate_hz: 48_000, num_audio_channels: 2} = result
    m = result.intrinsics
    assert m.total_samples == 96_000 and m.duration_seconds == 2.0
    assert m.duration_source == :streaminfo
    assert m.tags["TITLE"] == [String.duplicate("z", 270)]
    assert [0, 4, 2] == Enum.map(m.metadata_blocks, & &1.type)
    assert List.last(m.metadata_blocks).value.application_id == "app1"
    assert m.metadata_offset_space == :reconstructed_flac
    refute Map.has_key?(m, :audio_offset)
  end

  test "interleaved streams keep independent packet state and chain order" do
    data =
      packets(10, 0, 2, 0, ["unknown codec"]) <>
        packets(20, 0, 2, 0, [vorbis_id()]) <>
        packets(30, 0, 2, 0, [opus_id()]) <>
        packets(20, 1, 0, 0, [vorbis_tags(["TITLE=vorbis"]), setup()]) <>
        packets(30, 1, 0, 0, [opus_tags(["TITLE=opus"])]) <>
        packets(10, 1, 4, 0, [<<0>>]) <>
        packets(20, 2, 4, 44_100, [<<0>>]) <>
        packets(30, 2, 4, 48_312, [<<0xF8, 0>>]) <>
        packets(40, 0, 2, 0, [opus_id()]) <>
        packets(40, 1, 0, 0, [opus_tags(["TITLE=chain"])]) <>
        packets(40, 2, 4, 960, [<<0xF8, 0>>])

    result = FormatParser.parse(data)
    assert result.format == :vorbis
    assert result.intrinsics.ogg.primary_serial == 20
    assert result.intrinsics.tags["TITLE"] == ["vorbis"]
    assert [unknown, vorbis, opus, chain] = result.intrinsics.ogg.streams
    assert unknown.format == nil
    assert vorbis.metadata.tags["TITLE"] == ["vorbis"]
    assert opus.metadata.tags["TITLE"] == ["opus"]
    assert chain.metadata.tags["TITLE"] == ["chain"]
  end

  test "missing pages and invalid continuation suppress duration and retain known metadata" do
    first = packets(1, 0, 2, 0, [opus_id()])

    data =
      first <>
        packets(1, 2, 1, 0, [opus_tags(["TITLE=not trustworthy"])]) <>
        packets(1, 3, 4, 960, [<<0xF8>>])

    result = FormatParser.parse(data)
    assert result.format == :opus
    assert result.intrinsics.duration_seconds == nil
    assert [%{warnings: warnings, complete: false}] = result.intrinsics.ogg.streams
    assert :page_sequence_gap in warnings
    assert :packet_continuation_mismatch in warnings
    refute Map.has_key?(result.intrinsics, :tags)
  end

  test "truncated pages are safe and never borrow bytes from missing bodies" do
    first = packets(1, 0, 2, 0, [opus_id()])
    last = packets(1, 1, 4, 0, [opus_tags(["TITLE=abc"])])

    for n <- 0..(byte_size(last) - 1) do
      result = FormatParser.parse(first <> binary_part(last, 0, n))
      assert result.format == :opus
      refute result.intrinsics.ogg.complete
      assert result.intrinsics.duration_seconds == nil
    end

    assert FormatParser.parse("OggS") == {:error, "Unknown"}
    assert FormatParser.parse(packets(1, 0, 2, 0, ["theora"])) == {:error, "Unknown"}
  end

  test "bounded page directory does not stop counting complete pages" do
    header =
      packets(1, 0, 2, 0, [vorbis_id()]) <>
        packets(1, 1, 0, 0, [vorbis_tags([]), setup()])

    pages = for seq <- 2..4098, into: <<>>, do: packets(1, seq, 0, seq, [<<0>>])
    result = FormatParser.parse(header <> pages <> packets(1, 4099, 4, 44_100, [<<0>>]))
    ogg = result.intrinsics.ogg
    assert ogg.complete and not ogg.page_directory_complete
    assert length(ogg.pages) == 4096
    assert ogg.page_count == 4100
    assert result.intrinsics.duration_seconds == 1.0
  end

  test "seeded malformed pages never raise" do
    :rand.seed(:exsss, {2026, 12, 27})
    first = packets(1, 0, 2, 0, [opus_id()])

    for i <- 1..3000 do
      data = :rand.bytes(:rand.uniform(128) - 1)
      last = if rem(i, 2) == 0, do: "OggS" <> data, else: packets(1, 1, 4, -1, [data])
      assert %Audio{format: :opus} = FormatParser.parse(first <> last)
    end
  end

  test "stream limit stops safely and keeps the original identified codec" do
    first =
      packets(1, 0, 2, 0, [opus_id()]) <>
        packets(1, 1, 0, 0, [opus_tags([])]) <>
        packets(1, 2, 4, 960, [<<0xF8>>])

    extra = for serial <- 2..70, into: <<>>, do: packets(serial, 0, 6, 0, ["unknown"])
    ogg = FormatParser.parse(first <> extra).intrinsics.ogg
    assert ogg.stream_count == 64
    refute ogg.complete
    assert [{:ogg_stream_limit, _}] = ogg.warnings
  end

  test "missing EOS granule does not reuse an earlier timestamp as final duration" do
    data =
      packets(1, 0, 2, 0, [opus_id()]) <>
        packets(1, 1, 0, 0, [opus_tags([])]) <>
        packets(1, 2, 0, 960, [<<0xF8>>]) <>
        page(1, 3, 4, -1, [], <<>>)

    result = FormatParser.parse(data)
    assert result.intrinsics.duration_seconds == nil

    assert [%{last_granule: 960, eos_granule: nil, headers_complete: true}] =
             result.intrinsics.ogg.streams
  end
end
