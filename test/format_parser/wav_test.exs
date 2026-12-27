defmodule FormatParser.WAVTest do
  use ExUnit.Case, async: true

  defp chunk(id, body, endian \\ :little) do
    size = byte_size(body)
    id <> integer(size, 4, endian) <> body <> :binary.copy(<<0>>, rem(size, 2))
  end

  defp integer(n, size, :little), do: <<n::little-size(size * 8)>>
  defp integer(n, size, :big), do: <<n::big-size(size * 8)>>

  defp wave(chunks, kind \\ "RIFF") do
    data = IO.iodata_to_binary(chunks)
    endian = if kind == "RIFX", do: :big, else: :little
    kind <> integer(byte_size(data) + 4, 4, endian) <> "WAVE" <> data
  end

  defp pcm(endian \\ :little), do: format(1, 2, 48_000, 192_000, 4, 16, endian)

  defp format(tag, channels, rate, byte_rate, align, bits, endian) do
    for {n, width} <- [{tag, 2}, {channels, 2}, {rate, 4}, {byte_rate, 4}, {align, 2}, {bits, 2}],
        into: <<>>,
        do: integer(n, width, endian)
  end

  defp parse(chunks), do: FormatParser.parse(wave(chunks)).intrinsics
  defp entry(info, id), do: Enum.find(info.chunks, &(&1.id == id))
  defp value(info, id), do: entry(info, id).value
  defp field(str, width), do: str <> :binary.copy(<<0>>, width - byte_size(str))

  test "existing real WAV reports sample frames and duration without retaining audio" do
    result = FormatParser.parse(File.read!("priv/test.wav"))
    info = result.intrinsics
    assert result.sample_rate_hz == 48_000
    assert result.num_audio_channels == 2
    assert info.codec == :pcm
    assert info.data_bytes == 1_210_848
    assert info.sample_count == 302_712
    assert info.duration_seconds == 6.3065
    assert info.sample_count_source == :data
    assert info.warnings == []
    refute Map.has_key?(entry(info, "data"), :raw)
  end

  test "RIFF skips odd-sized chunks, permits fmt after unrelated chunks and reads trailing metadata" do
    info =
      parse([
        chunk("JUNK", <<7>>),
        chunk("fmt ", pcm()),
        chunk("data", <<0::64>>),
        chunk(
          "LIST",
          "INFO" <>
            chunk("INAM", "Original test\0") <>
            chunk("IART", "Test\0") <> chunk("INAM", "Second\0")
        ),
        chunk("zzzz", <<1, 2, 3>>)
      ])

    assert info.sample_count == 2
    assert Enum.map(info.chunks, & &1.id) == ["JUNK", "fmt ", "data", "LIST", "zzzz"]
    assert entry(info, "fmt ").offset == 22

    assert Enum.map(value(info, "LIST").entries, &{&1.id, &1.text}) == [
             {"INAM", "Original test"},
             {"IART", "Test"},
             {"INAM", "Second"}
           ]

    assert entry(info, "zzzz").raw == <<1, 2, 3>>
    assert info.warnings == []
  end

  test "RIFX uses big endian format, sizes, cue entries and sample count" do
    cue = <<1::32, 99::32, 2::32, "data", 0::32, 0::32, 2::32>>

    result =
      FormatParser.parse(
        wave(
          [
            chunk("fmt ", pcm(:big), :big),
            chunk("cue ", cue, :big),
            chunk("data", <<0::96>>, :big)
          ],
          "RIFX"
        )
      )

    assert result.format == :wav
    assert result.intrinsics.byte_order == :big
    assert result.sample_rate_hz == 48_000
    assert result.intrinsics.sample_count == 3
    assert [%{cue_id: 99, sample_offset: 2}] = value(result.intrinsics, "cue ").records
  end

  test "extensible PCM exposes real sample resolution and ordered channel layout" do
    guid = <<1::little-32, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71>>

    fmt =
      format(0xFFFE, 6, 48_000, 864_000, 18, 24, :little) <>
        <<22::little-16, 20::little-16, 0x3F::little-32, guid::binary>>

    info = parse([chunk("fmt ", fmt), chunk("data", <<0::144>>)])
    assert info.codec == :pcm
    assert info.wave_format.valid_bits_per_sample == 20

    assert info.wave_format.speaker_positions == [
             :front_left,
             :front_right,
             :front_center,
             :low_frequency,
             :back_left,
             :back_right
           ]

    assert info.sample_count == 1
    assert info.warnings == []
  end

  test "compressed formats use fact instead of guessing samples from compressed data size" do
    fmt = format(0x11, 1, 8_000, 4_000, 256, 4, :little) <> <<2::little-16, 505::little-16>>

    info =
      parse([chunk("fmt ", fmt), chunk("data", <<0::2048>>), chunk("fact", <<505::little-32>>)])

    assert info.codec == :ima_adpcm
    assert info.wave_format.samples_per_block == 505
    assert info.sample_count == 505
    assert info.sample_count_source == :fact
    assert parse([chunk("fmt ", fmt), chunk("data", <<0::2048>>)]).sample_count == nil
  end

  defp extended_wave(kind, samples) do
    tail =
      chunk("fmt ", pcm()) <>
        <<"data", 0xFFFFFFFF::little-32, 0::64>> <> <<"axml", 0xFFFFFFFF::little-32, "<a/>">>

    ds_payload =
      <<4 + 8 + 40 + byte_size(tail)::little-64, 8::little-64, samples::little-64, 1::little-32,
        "axml", 4::little-64>>

    <<kind::binary, 0xFFFFFFFF::little-32, "WAVE">> <> chunk("ds64", ds_payload) <> tail
  end

  test "RF64 resolves 64-bit data sizes and ds64 table entries" do
    info = FormatParser.parse(extended_wave("RF64", 2)).intrinsics
    assert info.container == "RF64"
    assert info.ds64.sample_count == 2
    assert info.sample_count_source == :ds64
    assert entry(info, "data").size == 8
    assert entry(info, "data").declared_size == 0xFFFFFFFF
    assert value(info, "axml").xml == "<a/>"
    assert info.warnings == []
  end

  test "RF64 exposes declared sizes beyond 4 GiB without allocating sample data" do
    huge = 0x1_0000_0000

    ds =
      chunk(
        "ds64",
        <<huge + 72::little-64, huge::little-64, div(huge, 4)::little-64, 0::little-32>>
      )

    file =
      <<"RF64", 0xFFFFFFFF::little-32, "WAVE">> <>
        ds <> chunk("fmt ", pcm()) <> <<"data", 0xFFFFFFFF::little-32, 0::32>>

    info = FormatParser.parse(file).intrinsics
    assert %{size: ^huge, available_size: 4, complete: false} = entry(info, "data")
    assert info.sample_count == div(huge, 4)
    assert :invalid_or_truncated_riff_size in info.warnings
    refute Map.has_key?(entry(info, "data"), :raw)
  end

  test "BW64 ignores the RF64 sample-count compatibility field" do
    info = FormatParser.parse(extended_wave("BW64", 999)).intrinsics
    assert info.container == "BW64"
    assert info.ds64.compatibility_dummy == 999
    assert info.ds64.sample_count == nil
    assert info.sample_count == 2
    assert info.sample_count_source == :data
  end

  test "broadcast extension versions preserve time reference, UMID and signed loudness" do
    bext =
      field("Synthetic test", 256) <>
        field("Origin", 32) <>
        field("ref", 32) <>
        "2026-12-27" <>
        "12:34:56" <>
        <<42::little-32, 1::little-32, 2::little-16, 1::512, -2300::little-signed-16,
          500::little-16, -100::little-signed-16, 0x7FFF::little-16, -2200::little-signed-16,
          0::1440>> <> "A=PCM\r\n"

    info = parse([chunk("fmt ", pcm()), chunk("bext", bext)])

    assert %{
             description: "Synthetic test",
             version: 2,
             time_reference: 4_294_967_338,
             coding_history: "A=PCM\r\n"
           } = value(info, "bext")

    assert %{
             integrated_lufs: -23.0,
             range_lu: 5.0,
             max_true_peak_dbtp: -1.0,
             max_momentary_lufs: nil,
             max_short_term_lufs: -22.0
           } = value(info, "bext").loudness

    assert byte_size(value(info, "bext").umid) == 64

    v0 =
      binary_part(bext, 0, 346) <>
        <<0::little-16>> <> binary_part(bext, 348, byte_size(bext) - 348)

    assert %{version: 0, umid: nil, loudness: nil} = value(parse([chunk("bext", v0)]), "bext")
  end

  test "cue, labels, notes, text regions, playlist, instrument and sampler loops" do
    cue =
      <<1::little-32, 7::little-32, 8::little-32, "data", 0::little-32, 0::little-32,
        8::little-32>>

    adtl =
      "adtl" <>
        chunk("labl", <<7::little-32, "Marker\0">>) <>
        chunk("note", <<7::little-32, "Note\0">>) <>
        chunk(
          "ltxt",
          <<7::little-32, 20::little-32, "rgn ", 1::little-16, 2::little-16, 3::little-16,
            65_001::little-16, "Region\0">>
        )

    sampler =
      <<0::32, 0::32, 20_833::little-32, 60::little-32, 0::32, 0::32, 0::32, 1::little-32,
        2::little-32, 7::little-32, 0::32, 8::little-32, 20::little-32, 0::32, 3::little-32, 1,
        2>>

    info =
      parse([
        chunk("cue ", cue),
        chunk("LIST", adtl),
        chunk("plst", <<1::little-32, 7::little-32, 20::little-32, 3::little-32>>),
        chunk("smpl", sampler),
        chunk("inst", <<60, -12::signed-8, -2::signed-8, 24, 96, 1, 127>>)
      ])

    assert [%{cue_id: 7, sample_offset: 8}] = value(info, "cue ").records

    assert [
             %{value: %{text: "Marker"}},
             %{value: %{text: "Note"}},
             %{value: %{sample_length: 20, code_page: 65_001}}
           ] = value(info, "LIST").entries

    assert [%{cue_id: 7, sample_length: 20, loops: 3}] = value(info, "plst").records

    assert %{
             midi_unity_note: 60,
             sampler_data: <<1, 2>>,
             loops: %{records: [%{start_sample: 8, end_sample: 20, play_count: 3}]}
           } = value(info, "smpl")

    assert %{fine_tune_cents: -12, gain_db: -2} = value(info, "inst")
  end

  test "wavl includes silent sample runs and multiple data chunks" do
    info =
      parse([
        chunk("fmt ", pcm()),
        chunk(
          "LIST",
          "wavl" <>
            chunk("data", <<0::64>>) <>
            chunk("slnt", <<10::little-32>>) <> chunk("data", <<0::32>>)
        )
      ])

    assert info.data_bytes == 12
    assert info.silence_samples == 10
    assert info.sample_count == 13
    assert length(info.data_chunks) == 2
    refute Map.has_key?(entry(info, "LIST"), :raw)
  end

  test "ADM track IDs, uncompressed and compressed XML, and timed XML alignment" do
    chna =
      <<1::little-16, 1::little-16, 1::little-16, "ATU_00000001", "AT_00010001_01", "AP_00010001",
        0, 0::320>>

    xml = "<x/>"
    sub = <<byte_size(xml)::little-32, 100::little-32, xml::binary>>

    sxml =
      <<0::little-16, 4 + byte_size(sub)::little-64, 1::little-32, sub::binary, 1::little-32,
        14::little-64, 0::little-64>>

    info =
      parse([
        chunk("chna", chna),
        chunk("axml", xml),
        chunk("iXML", "<i/>"),
        chunk("bxml", <<1::little-16, 31, 139, 0>>),
        chunk("sxml", sxml)
      ])

    assert %{
             num_tracks: 1,
             num_uids: 1,
             complete: true,
             entries: [%{track_index: 1, uid: "ATU_00000001"}, %{track_index: 0}]
           } = value(info, "chna")

    assert value(info, "axml").xml == xml

    assert value(info, "bxml") == %{
             compression: :gzip,
             compression_id: 1,
             compressed_data: <<31, 139, 0>>
           }

    assert %{
             segments_complete: true,
             segments: [%{sample_count: 100, xml: "<x/>"}],
             alignment_points: %{entries: [%{byte_offset: 14, sample_offset: 0}]}
           } = value(info, "sxml")
  end

  test "cart, peak levels, envelope, character set, MD5 and ID3 header" do
    cart =
      "0101" <>
        field("Test title", 64) <>
        :binary.copy(<<0>>, 384) <>
        :binary.copy(<<0>>, 228) <>
        <<-5::little-signed-32, "MRK ", 123::little-32, 0::448, 0::2208>> <>
        field("https://example.test/", 1024) <> "TAG"

    peak =
      <<1::little-32, 123::little-32, 0.5::little-float-32, 4::little-32, 0x7F800000::little-32,
        5::little-32>>

    levl =
      <<0::32, 1::little-32, 2::little-32, 256::little-32, 1::little-32, 1::little-32,
        0xFFFFFFFF::little-32, 128::little-32, 0::704, 1, 2>>

    info =
      parse([
        chunk("cart", cart),
        chunk("PEAK", peak),
        chunk("levl", levl),
        chunk("CSET", <<65_001::little-16, 1::little-16, 2::little-16, 3::little-16>>),
        chunk("MD5 ", <<1::128>>),
        chunk("id3 ", <<"ID3", 4, 0, 0, 0, 0, 0, 1, 0>>)
      ])

    assert %{
             title: "Test title",
             level_reference: -5,
             post_timers: [%{usage: "MRK ", value: 123} | _],
             url: "https://example.test/",
             tag_text: "TAG"
           } = value(info, "cart")

    assert [%{value: 0.5, position: 4}, %{value: nil, value_bits: 0x7F800000}] =
             value(info, "PEAK").peaks

    assert %{peak_data_available: true, expected_peak_bytes: 2} = value(info, "levl")
    assert value(info, "CSET").code_page == 65_001
    assert value(info, "MD5 ").md5 == "00000000000000000000000000000001"
    assert %{version: {4, 0}, tag_size: 1} = value(info, "id3 ")
  end

  test "truncated chunks, invalid format, missing ds64 and metadata budgets are safe" do
    info =
      FormatParser.parse(
        <<"RIFF", 100::little-32, "WAVE", "fmt ", 16::little-32, pcm()::binary, "data",
          100::little-32, 0>>
      ).intrinsics

    assert :invalid_or_truncated_riff_size in info.warnings
    assert Enum.any?(info.warnings, &match?({:truncated_chunk, _}, &1))
    assert info.sample_count == nil
    assert FormatParser.parse(wave([chunk("fmt ", <<1>>)])).intrinsics.warnings != []

    assert :missing_or_truncated_ds64 in FormatParser.parse(
             <<"RF64", 0xFFFFFFFF::little-32, "WAVE">>
           ).intrinsics.warnings

    oversized = chunk("iXML", :binary.copy(<<65>>, 1_048_577))
    info = parse([oversized, chunk("fmt ", pcm()), chunk("data", <<0::32>>)])
    assert Enum.any?(info.warnings, &match?({:metadata_payload_limit, "iXML", _}, &1))
    assert info.sample_count == 1
    assert value(parse([chunk("cue ", <<0xFFFFFFFF::little-32>>)]), "cue ").complete == false
  end

  test "chunk count limit and container boundaries prevent unbounded scans" do
    info = parse(List.duplicate(chunk("JUNK", <<>>), 4097))
    assert length(info.chunks) == 4096
    assert Enum.any?(info.warnings, &match?({:chunk_count_limit, _}, &1))

    info =
      FormatParser.parse(wave([chunk("fmt ", pcm())]) <> chunk("INAM", "Not in RIFF")).intrinsics

    assert info.trailing_bytes > 0
    assert entry(info, "INAM") == nil
  end

  test "arbitrary short/truncated WAVE inputs never crash" do
    source =
      wave([
        chunk("fmt ", pcm()),
        chunk("LIST", "INFO" <> chunk("INAM", "test\0")),
        chunk("data", <<0::64>>)
      ])

    for size <- 12..byte_size(source) do
      assert %FormatParser.Audio{format: :wav} = FormatParser.parse(binary_part(source, 0, size))
    end
  end
end
