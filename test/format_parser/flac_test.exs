defmodule FormatParser.FLACTest do
  use ExUnit.Case, async: true

  alias FormatParser.Audio

  defp block(type, last, data), do: <<last::1, type::7, byte_size(data)::24, data::binary>>

  defp streaminfo(rate \\ 48_000, channels \\ 2, bits \\ 24, samples \\ 96_000, md5 \\ <<0::128>>) do
    <<1024::16, 4096::16, 0::24, 8192::24, rate::20, channels - 1::3, bits - 1::5, samples::36,
      md5::binary>>
  end

  defp file(blocks, audio \\ <<>>) do
    last = length(blocks) - 1

    metadata =
      blocks
      |> Enum.with_index()
      |> Enum.map(fn {{type, data}, i} -> block(type, if(i == last, do: 1, else: 0), data) end)

    IO.iodata_to_binary(["fLaC", metadata, audio])
  end

  defp metadata(blocks), do: FormatParser.parse(file([{0, streaminfo()} | blocks])).intrinsics

  defp values(meta, type),
    do: for(block <- meta.metadata_blocks, block.type == type, do: block.value)

  defp le(data), do: <<byte_size(data)::little-32, data::binary>>
  defp be(data), do: <<byte_size(data)::32, data::binary>>

  defp comments(fields, vendor \\ "Test encoder") do
    IO.iodata_to_binary([le(vendor), <<length(fields)::little-32>> | Enum.map(fields, &le/1)])
  end

  defp image(type, mime, description, bytes, declared_size \\ nil) do
    IO.iodata_to_binary([
      <<type::32>>,
      be(mime),
      be(description),
      <<320::32, 240::32, 24::32, 0::32, declared_size || byte_size(bytes)::32>>,
      bytes
    ])
  end

  defp cue_track(number, offset, non_audio, emphasis, indices) do
    isrc = "USABC1234567"

    IO.iodata_to_binary([
      <<offset::64, number::8, isrc::binary-size(12), non_audio::1, emphasis::1, 0::110,
        length(indices)::8>>
      | Enum.map(indices, fn {sample, index} -> <<sample::64, index::8, 0::24>> end)
    ])
  end

  defp cue_sheet(tracks) do
    catalog = "1234567890123"

    IO.iodata_to_binary([
      <<catalog::binary, 0::920, 88_200::64, 1::1, 0::2071, length(tracks)::8>> | tracks
    ])
  end

  test "existing FLAC fixture agrees with ffprobe" do
    data = File.read!("priv/test.flac")
    result = FormatParser.parse(data)
    assert %Audio{format: :flac, sample_rate_hz: 96_000, num_audio_channels: 2} = result
    meta = result.intrinsics
    assert meta.bits_per_sample == 24
    assert meta.total_samples == 3_828_096
    assert_in_delta meta.duration_seconds, 39.876, 0.000001
    assert meta.streaminfo.audio_md5 == "e5d100c63f5188900c66b6a6a08ce2eb"
    assert meta.metadata_complete
    # Offset independently walked using FLAC metadata block lengths.
    assert meta.audio_offset == 60_099
    assert meta.audio_bytes == 16_592_678
    assert meta.warnings == []

    assert [%{mime_type: "image/jpeg", picture_kind: :front_cover, complete: true}] =
             values(meta, 6)

    assert meta.tags["TITLE"] == ["Bee Moved"]
  end

  test "streaminfo decodes all fields and handles unknown values" do
    md5 = <<1::128>>
    result = FormatParser.parse(file([{0, streaminfo(48_000, 1, 16, 0, md5)}]))
    assert result.num_audio_channels == 1
    assert result.sample_rate_hz == 48_000

    assert result.intrinsics.streaminfo == %{
             min_block_size: 1024,
             max_block_size: 4096,
             min_frame_size: nil,
             max_frame_size: 8192,
             sample_rate_hz: 48_000,
             channels: 1,
             bits_per_sample: 16,
             total_samples: nil,
             duration_seconds: nil,
             audio_md5: "00000000000000000000000000000001"
           }

    result = FormatParser.parse(file([{0, streaminfo(0, 8, 32, 0xFFFFFFFFF)}]))
    assert result.num_audio_channels == 8
    assert result.intrinsics.bits_per_sample == 32
    assert result.intrinsics.total_samples == 0xFFFFFFFFF
    assert result.intrinsics.duration_seconds == nil
    assert result.intrinsics.streaminfo.audio_md5 == nil
  end

  test "walks ordered blocks until final flag, never interpreting frames as metadata" do
    audio = <<128, 0, 0, 0, 255, 248>>

    result =
      FormatParser.parse(
        file([{0, streaminfo()}, {1, <<0, 0>>}, {42, "first"}, {42, "second"}], audio)
      )

    meta = result.intrinsics
    assert Enum.map(meta.metadata_blocks, & &1.type) == [0, 1, 42, 42]
    assert Enum.map(meta.metadata_blocks, & &1.offset) == [4, 42, 48, 57]
    assert [%{padding_bytes: 2}] = values(meta, 1)
    assert [%{data: "first"}, %{data: "second"}] = values(meta, 42)
    assert meta.metadata_complete
    assert meta.audio_offset == 67
    assert meta.audio_bytes == byte_size(audio)
    assert meta.warnings == []
  end

  test "application IDs and unknown payloads remain binary and bounded" do
    large = :binary.copy(<<255>>, 70_000)

    meta =
      metadata([{2, <<0, 255, 1, 2, "abc">>}, {2, "riff" <> large}, {126, large}, {127, <<42>>}])

    assert [first, second] = values(meta, 2)

    assert first == %{
             application_id: <<0, 255, 1, 2>>,
             data: "abc",
             data_size: 3,
             data_complete: true
           }

    assert second.application_id == "riff"
    assert second.data_size == 70_000
    assert byte_size(second.data) == 65_536
    refute second.data_complete
    assert [%{data_size: 70_000, data_complete: false}] = values(meta, 126)
    assert Enum.any?(meta.warnings, &match?({:forbidden_block_type, _}, &1))
  end

  test "seek table keeps sample offsets, frame samples and placeholder records" do
    payload =
      <<0::64, 0::64, 1024::16, 8192::64, 900::64, 4096::16, 0xFFFFFFFFFFFFFFFF::64, 99::64,
        12::16>>

    assert [%{complete: true, point_count: 3, points: points}] =
             values(metadata([{3, payload}]), 3)

    assert points == [
             %{sample_number: 0, stream_offset: 0, frame_samples: 1024, placeholder: false},
             %{sample_number: 8192, stream_offset: 900, frame_samples: 4096, placeholder: false},
             %{
               sample_number: 0xFFFFFFFFFFFFFFFF,
               stream_offset: 99,
               frame_samples: 12,
               placeholder: true
             }
           ]

    assert [%{complete: false, point_count: 3}] = values(metadata([{3, payload <> <<1>>}]), 3)
  end

  test "Vorbis comments preserve order, duplicates, spelling, unicode, and equals signs" do
    fields = [
      "ARTIST=One",
      "artist=Two",
      "TITLE=Çığ",
      "COMMENT=a=b",
      "EMPTY=",
      "WAVEFORMATEXTENSIBLE_CHANNEL_MASK=0x3F",
      "REPLAYGAIN_TRACK_GAIN=-2.5 dB"
    ]

    meta = metadata([{4, comments(fields, "encoder")}])

    assert [%{vendor: "encoder", field_count: 7, complete: true, fields: parsed}] =
             values(meta, 4)

    assert Enum.map(parsed, &(&1.name <> "=" <> &1.value)) == fields
    assert Enum.at(parsed, 5).channel_mask == 63
    assert meta.tags["ARTIST"] == ["One", "Two"]
    assert meta.tags["TITLE"] == ["Çığ"]
    assert meta.tags["COMMENT"] == ["a=b"]
    assert meta.tags["EMPTY"] == [""]
  end

  test "malformed comments preserve raw data, and truncation retains preceding fields" do
    meta = metadata([{4, comments(["TITLE=good", "broken", <<"X=", 255>>, <<0, "=bad">>])}])

    assert [%{fields: [valid, malformed, invalid, invalid_name], complete: false}] =
             values(meta, 4)

    assert valid.valid
    assert malformed == %{raw: "broken", valid: false}
    assert invalid == %{raw: <<"X=", 255>>, valid: false}
    assert invalid_name == %{raw: <<0, "=bad">>, valid: false}
    assert meta.tags == %{"TITLE" => ["good"]}

    payload = le("vendor") <> <<2::little-32>> <> le("TITLE=good") <> <<0xFFFFFFFF::little-32, 1>>

    assert [%{fields: [%{value: "good"}], complete: false, field_count: 2}] =
             values(metadata([{4, payload}]), 4)
  end

  test "cuesheet retains catalog, lead-in, tracks, pre-emphasis and index offsets" do
    data =
      cue_sheet([cue_track(1, 0, 0, 1, [{0, 0}, {588, 1}]), cue_track(170, 882_000, 1, 0, [])])

    assert [
             %{
               media_catalog_number: "1234567890123",
               compact_disc: true,
               lead_in_samples: 88_200,
               track_count: 2,
               tracks: [first, second],
               complete: true
             }
           ] =
             values(metadata([{5, data}]), 5)

    assert first.isrc == "USABC1234567"
    assert first.pre_emphasis and first.audio
    assert first.indices == [%{number: 0, offset_samples: 0}, %{number: 1, offset_samples: 588}]
    assert second.number == 170
    assert second.offset_samples == 882_000
    refute second.audio
    assert second.indices == []

    truncated = binary_part(data, 0, byte_size(data) - 1)
    assert [%{tracks: [_], complete: false}] = values(metadata([{5, truncated}]), 5)
  end

  test "embedded and linked pictures preserve type, declared geometry and exact payload location" do
    first = image(3, "image/png", "cover", <<1, 2, 3>>)
    second = image(4, "-->", "back", "https://example.invalid/cover.png")
    binary = file([{0, streaminfo()}, {6, first}, {6, second}])
    meta = FormatParser.parse(binary).intrinsics
    assert [cover, link] = values(meta, 6)

    assert %{
             picture_kind: :front_cover,
             mime_type: "image/png",
             width: 320,
             height: 240,
             color_depth: 24,
             indexed_colors: 0,
             description: "cover",
             data_size: 3,
             complete: true,
             linked: false
           } = cover

    assert binary_part(binary, cover.data_offset, cover.data_size) == <<1, 2, 3>>
    assert link.picture_kind == :back_cover
    assert link.linked
    assert link.uri == "https://example.invalid/cover.png"
    refute Map.has_key?(cover, :data)
  end

  test "large picture stores metadata without storing pixel payload" do
    pixels = :binary.copy(<<0>>, 2_000_000)

    assert [%{data_size: 2_000_000, complete: true}] =
             values(metadata([{6, image(3, "image/png", "", pixels)}]), 6)

    assert [%{data_size: 100, available_data_size: 1, complete: false}] =
             values(metadata([{6, image(3, "image/png", "", <<0>>, 100)}]), 6)
  end

  test "truncated metadata reports available length and preserves streaminfo" do
    input = "fLaC" <> block(0, 0, streaminfo()) <> <<1::1, 4::7, 100::24, 1, 2>>
    result = FormatParser.parse(input)
    assert result.num_audio_channels == 2
    meta = result.intrinsics
    refute meta.metadata_complete
    assert meta.audio_offset == nil
    assert meta.audio_bytes == nil

    assert [%{complete: false, size: 100, available_size: 2, value: nil}] =
             Enum.filter(meta.metadata_blocks, &(&1.type == 4))

    assert {:truncated_metadata_block, 42} in meta.warnings
  end

  test "invalid or absent streaminfo never invents audio properties" do
    for input <- [
          "fLaC",
          "fLaC" <> <<128>>,
          file([{0, <<1>>}]),
          file([{1, <<0>>}, {0, streaminfo()}])
        ] do
      result = FormatParser.parse(input)
      assert result.format == :flac
      assert result.sample_rate_hz == nil
      assert result.num_audio_channels == nil
      assert :missing_or_invalid_streaminfo in result.intrinsics.warnings
    end

    result = FormatParser.parse(file([{0, streaminfo()}, {0, streaminfo(44_100, 1)}]))
    assert result.sample_rate_hz == 48_000
    assert {:duplicate_metadata_block, 0} in result.intrinsics.warnings
  end

  test "huge counts are bounded before allocation" do
    points = :binary.copy(<<0::144>>, 5000)
    meta = metadata([{3, points}])
    assert [%{point_count: 5000, points: parsed, complete: false}] = values(meta, 3)
    assert length(parsed) == 4096

    fields = :binary.copy(le("A=B"), 5000)
    payload = le("vendor") <> <<0xFFFFFFFF::little-32>> <> fields

    assert [%{field_count: 0xFFFFFFFF, fields: parsed, complete: false}] =
             values(metadata([{4, payload}]), 4)

    assert length(parsed) == 4096
    assert %{warnings: warnings} = metadata([{4, <<0xFFFFFFFF::little-32>>}])
    assert {:invalid_vorbis_comment_header, 42} in warnings
  end

  test "aggregate record and block limits prevent unbounded work" do
    payload = comments(List.duplicate("A=B", 4096))
    meta = metadata(List.duplicate({4, payload}, 5))
    assert Enum.map(values(meta, 4), &length(&1.fields)) == [4096, 4096, 4096, 4096, 0]
    meta = metadata(List.duplicate({1, <<>>}, 4100))
    assert length(meta.metadata_blocks) == 4096
    refute meta.metadata_complete
    assert :metadata_block_limit in meta.warnings
  end

  test "oversized structured data and aggregate decoding budget preserve directory" do
    oversized = :binary.copy(<<0>>, 1_048_577)
    assert [nil] = values(metadata([{4, oversized}]), 4)

    payload = :binary.copy(<<0>>, 65_536)
    meta = metadata(List.duplicate({10, payload}, 130))
    assert length(meta.metadata_blocks) == 131
    assert meta.metadata_complete
    assert Enum.any?(meta.warnings, &match?({:metadata_decode_budget, _}, &1))
    assert List.last(meta.metadata_blocks).value == nil
  end

  test "every truncated prefix of a synthetic file is safe" do
    binary =
      file([
        {0, streaminfo()},
        {4, comments(["X=Y"])},
        {6, image(3, "image/png", "cover", <<1, 2, 3>>)}
      ])

    for n <- 4..byte_size(binary) do
      assert %Audio{format: :flac} = FormatParser.parse(binary_part(binary, 0, n))
    end
  end

  test "seeded malformed blocks never raise at the public entry point" do
    :rand.seed(:exsss, {2026, 12, 27})

    for i <- 1..3000 do
      type = rem(i, 128)
      payload = :rand.bytes(:rand.uniform(256) - 1)
      declared = if rem(i, 3) == 0, do: byte_size(payload) + 1, else: byte_size(payload)

      input =
        "fLaC" <> block(0, 0, streaminfo()) <> <<1::1, type::7, declared::24, payload::binary>>

      assert %Audio{format: :flac, sample_rate_hz: 48_000, num_audio_channels: 2} =
               FormatParser.parse(input)
    end
  end
end
