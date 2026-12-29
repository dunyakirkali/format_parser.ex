defmodule FormatParser.AACTest do
  use ExUnit.Case, async: true
  alias FormatParser.Audio

  defp frame(payload, opts \\ []) do
    protection = Keyword.get(opts, :protection, 1)
    blocks = Keyword.get(opts, :blocks, 0)
    crc = Keyword.get(opts, :crc, <<>>)
    size = 7 + byte_size(crc) + byte_size(payload)

    <<0xFFF::12, Keyword.get(opts, :id, 0)::1, 0::2, protection::1,
      Keyword.get(opts, :profile, 1)::2, Keyword.get(opts, :rate, 4)::4,
      Keyword.get(opts, :private, 0)::1, Keyword.get(opts, :channels, 2)::3,
      Keyword.get(opts, :original, 0)::1, Keyword.get(opts, :home, 0)::1,
      Keyword.get(opts, :copyright_bit, 0)::1, Keyword.get(opts, :copyright_start, 0)::1,
      size::13, Keyword.get(opts, :fullness, 0x7FF)::11, blocks::2, crc::binary, payload::binary>>
  end

  defp pce(prefix, comment \\ "PCE") do
    # Stereo front pair, rear single channel, one LFE, associated data and coupling.
    body =
      <<prefix::bitstring, 4::4, 1::2, 4::4, 1::4, 0::4, 1::4, 1::2, 1::3, 1::4, 1::1, 3::4, 1::1,
        4::4, 1::1, 2::2, 1::1, 1::1, 0::4, 0::1, 1::4, 2::4, 3::4, 1::1, 4::4>>

    padding = rem(8 - rem(bit_size(body), 8), 8)
    <<body::bitstring, 0::size(padding), byte_size(comment), comment::binary>>
  end

  defp meta(data), do: FormatParser.parse(data).intrinsics

  test "existing ADTS file matches independent frame walk and codec properties" do
    result = FormatParser.parse(File.read!("priv/test.aac"))
    assert %Audio{format: :aac, sample_rate_hz: 44_100, num_audio_channels: 2} = result
    m = result.intrinsics
    assert m.transport == :adts
    assert m.first_frame.profile == :lc
    assert m.first_frame.mpeg_version == 4
    assert m.frame_count == 4557
    assert m.sample_count == 4_666_368
    assert m.audio_bytes == 1_758_426
    assert m.complete
    assert m.directory_truncated
    assert length(m.frames) == 4096
    assert_in_delta m.duration_seconds, 105.8133333333, 1.0e-8
    assert m.variable_frame_sizes
    assert m.variable_bitrate_indicated
  end

  test "FFmpeg-written MPEG-2 ADTS and ID3 metadata are recognised as AAC rather than MP3" do
    r = FormatParser.parse(File.read!("priv/test-aac-mpeg2-silence.aac"))
    assert %Audio{format: :aac, sample_rate_hz: 48_000, num_audio_channels: 1} = r
    m = r.intrinsics
    assert m.first_frame.mpeg_version == 2
    assert m.first_frame.profile == :lc
    assert m.tags["TIT2"] == ["Synthetic AAC silence"]
    assert m.ape.complete

    assert Enum.any?(
             m.ape.items,
             &(&1.key == "TIT2" and &1.value.text == ["Synthetic AAC silence"])
           )

    # ffprobe packet positions/sizes: 77..157 inclusive.
    assert m.audio_region_start == 77
    assert m.audio_region_end == 158
    assert m.audio_bytes == 81
    assert m.complete
    assert m.frame_count == 6
    assert_in_delta m.duration_seconds, 0.128, 1.0e-8
    assert m.first_frame_offset == 77
  end

  test "all valid sampling indices, channel configurations and profiles" do
    rates = [
      96_000,
      88_200,
      64_000,
      48_000,
      44_100,
      32_000,
      24_000,
      22_050,
      16_000,
      12_000,
      11_025,
      8_000,
      7_350
    ]

    for {rate, index} <- Enum.with_index(rates), channels <- 0..7, profile <- 0..3 do
      r = FormatParser.parse(frame(<<0>>, rate: index, channels: channels, profile: profile))
      assert r.sample_rate_hz == rate
      assert r.num_audio_channels == Enum.at([nil, 1, 2, 3, 4, 5, 6, 8], channels)
      assert r.intrinsics.first_frame.audio_object_type == profile + 1
    end
  end

  test "CRC-protected MPEG-2 and multiple raw data blocks" do
    one =
      frame(<<0, 0>>, id: 1, protection: 0, crc: <<0x1234::16>>, private: 1, original: 1, home: 1)

    two = frame(<<0::48>>, id: 1, protection: 0, blocks: 1, crc: <<3::16, 0xABCD::16>>)
    m = meta(one <> two)
    assert m.frame_count == 2
    assert m.raw_data_block_count == 3
    assert m.sample_count == 3072
    assert m.crc_frame_count == 2

    assert [
             %{
               header_crc: 0x1234,
               raw_data_block_positions: [],
               private: true,
               original: true,
               home: true
             },
             %{header_crc: 0xABCD, raw_data_block_positions: [3], raw_data_block_count: 2}
           ] = m.frames
  end

  test "rate changes retain configurations and duration uses each rate" do
    m = meta(frame(<<0>>, rate: 4, fullness: 100) <> frame(<<0, 1, 2>>, rate: 3, fullness: 200))
    assert m.configurations == %{{4, 2, 44_100, 2} => 1, {4, 2, 48_000, 2} => 1}
    assert m.warnings == [:configuration_changes]
    assert_in_delta m.duration_seconds, 1024 / 44_100 + 1024 / 48_000, 1.0e-8
    assert m.variable_frame_sizes
    refute m.variable_bitrate_indicated
  end

  test "copyright ID reconstructed from 72 header bits starting at identification_start" do
    id = "COPYRIGHT"

    frames =
      for {bit, index} <- Enum.with_index(for <<bit::1 <- id>>, do: bit) do
        frame(<<0>>, copyright_bit: bit, copyright_start: if(index == 0, do: 1, else: 0))
      end

    assert meta(IO.iodata_to_binary(frames)).copyright_id == id
  end

  test "ADTS channel configuration zero can derive channels from a leading PCE" do
    m = meta(frame(pce(<<5::3>>), channels: 0))
    assert m.channels == 4
    assert m.program_config.comment == "PCE"
    assert m.program_config.front_elements == [%{channel_pair: true, tag: 0}]
    assert m.program_config.back_elements == [%{channel_pair: false, tag: 1}]
    assert m.program_config.lfe_elements == [2]
    assert m.program_config.associated_data_elements == [3]
    assert m.program_config.coupling_elements == [%{independent_switch: true, tag: 4}]
    assert m.program_config.mono_mixdown_element == 3
    assert m.program_config.stereo_mixdown_element == 4
    assert m.program_config.matrix_mixdown == %{index: 2, pseudo_surround: true}
  end

  test "ADIF CBR header, copyright and program buffer fullness" do
    prefix = <<"ADIF", 1::1, "COPYRIGHT", 1::1, 0::1, 0::1, 128_000::23, 0::4, 0xABCDE::20>>
    data = pce(prefix) <> <<0, 0, 0>>
    r = FormatParser.parse(data)
    assert %Audio{format: :aac, sample_rate_hz: 44_100, num_audio_channels: 4} = r
    m = r.intrinsics
    assert m.transport == :adif
    assert m.copyright_id == "COPYRIGHT"
    assert m.bitstream_type == :cbr
    assert m.declared_bitrate_bps == 128_000
    assert m.declared_program_count == 1
    assert [%{buffer_fullness: 0xABCDE}] = m.programs
    assert m.header_size == byte_size(data) - 3
    assert m.header_complete
    assert m.duration_seconds == nil
  end

  test "ADIF variable rate with two program configurations; no invented duration" do
    first = pce(<<"ADIF", 0::1, 0::1, 1::1, 1::1, 96_000::23, 1::4>>)
    data = first <> pce(<<>>, "second")
    m = meta(data)
    assert m.bitstream_type == :vbr
    assert m.declared_program_count == 2
    assert [%{buffer_fullness: nil}, %{comment: "second"}] = m.programs
    assert m.header_complete
    assert is_nil(m.duration_seconds)
  end

  test "truncated frames retain only complete samples and do not claim a duration" do
    f = frame(<<1, 2, 3, 4>>)
    m = meta(f <> binary_part(f, 0, 8))
    assert m.frame_count == 1
    assert m.sample_count == 1024
    assert m.duration_seconds == nil
    assert m.warnings == [{:truncated_adts_frame, byte_size(f)}]
    refute m.complete
    assert meta(<<"ADIF">>).warnings == [:truncated_adif_header]
  end

  test "invalid ADTS sample rate, layer and MPEG-2 reserved profile are rejected" do
    for data <- [
          frame(<<0>>, rate: 15),
          frame(<<0>>, id: 1, profile: 3),
          <<0xFF, 0xF5, 0, 0, 0, 0, 0, 0>>
        ] do
      assert FormatParser.parse(data) == {:error, "Unknown"}
    end
  end

  test "unprotected frames with four raw data blocks retain the core sample count" do
    m = meta(frame(<<0, 0, 0, 0>>, blocks: 3))
    assert m.raw_data_block_count == 4
    assert m.sample_count == 4096
    assert m.crc_frame_count == 0
    assert_in_delta m.duration_seconds, 4096 / 44_100, 1.0e-8
  end

  test "ADTS frame directory stays bounded and scans all complete frames" do
    m = meta(:binary.copy(frame(<<0>>), 4100))
    assert m.frame_count == 4100
    assert length(m.frames) == 4096
    assert m.directory_truncated
    assert m.complete
  end

  test "bounded and total on seeded malformed ADTS, ADIF and leading tag inputs" do
    :rand.seed(:exsss, {317, 41, 52})

    for i <- 1..3000 do
      payload = :rand.bytes(rem(i, 100))
      data = Enum.at([<<0xFF, 0xF1>>, <<0xFF, 0xF0>>, "ADIF"], rem(i, 3)) <> payload

      assert match?(%Audio{}, FormatParser.parse(data)) or
               match?({:error, _}, FormatParser.parse(data))
    end
  end
end
