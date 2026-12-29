defmodule FormatParser.PNGTest do
  use ExUnit.Case, async: true

  @signature <<137, 80, 78, 71, 13, 10, 26, 10>>

  defp chunk(type, data) do
    <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>
  end

  defp header(color, depth), do: chunk("IHDR", <<2::32, 2::32, depth, color, 0, 0, 0>>)

  defp png(chunks, color \\ 2, depth \\ 8) do
    pixels = :zlib.compress(<<0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0>>)

    IO.iodata_to_binary([
      @signature,
      header(color, depth),
      chunks,
      chunk("IDAT", pixels),
      chunk("IEND", <<>>)
    ])
  end

  test "retains original header fields and inventories every chunk" do
    bytes =
      png([chunk("pHYs", <<3780::32, 3780::32, 1>>), chunk("tIME", <<2025::16, 1, 2, 3, 4, 60>>)])

    assert %FormatParser.Image{format: :png, width_px: 2, height_px: 2, intrinsics: m} =
             FormatParser.parse(bytes)

    assert m.bit_depth == 8
    assert m.color_type == 2
    assert m.physical_dimensions.unit == :meter
    assert_in_delta m.physical_dimensions.dpi_x, 96, 0.1
    assert m.modified_at.second == 60
    assert m.modified_at.timezone == :utc
    assert Enum.map(m.chunks, & &1.type) == ~w(IHDR pHYs tIME IDAT IEND)
    assert Enum.all?(m.chunks, & &1.crc_valid)
    assert m.image_data_bytes == 11
    assert m.warnings == []
  end

  test "all text variants preserve repetition, order, and encoding, even after IDAT" do
    bytes =
      png([
        chunk("tEXt", <<"Author", 0, 0xE9>>),
        chunk("zTXt", <<"Comment", 0, 0, :zlib.compress("hello")::binary>>),
        chunk("iTXt", <<"Description", 0, 0, 0, "tr", 0, "Açıklama", 0, "Merhaba">>),
        chunk(
          "iTXt",
          <<"Description", 0, 1, 0, "en", 0, "Description", 0, :zlib.compress("hello 🌍")::binary>>
        )
      ])

    partial = binary_part(bytes, 0, byte_size(bytes) - 12)
    bytes = partial <> chunk("tEXt", <<"Author", 0, "second">>) <> chunk("IEND", <<>>)
    m = FormatParser.parse(bytes).intrinsics
    assert Enum.map(m.text, & &1.value) == ["é", "hello", "Merhaba", "hello 🌍", "second"]
    assert Enum.at(m.text, 2).translated_keyword == "Açıklama"
    assert Enum.at(m.text, 3).compressed
    assert m.warnings == []
  end

  test "color space, HDR, and profile payloads" do
    icc = <<1, 2, 3, 4>>
    exif = <<"II", 42::little-16, 8::little-32, 0::little-16, 0::little-32>>

    bytes =
      png([
        chunk("gAMA", <<45_455::32>>),
        chunk(
          "cHRM",
          <<31_270::32, 32_900::32, 64_000::32, 33_000::32, 30_000::32, 60_000::32, 15_000::32,
            6000::32>>
        ),
        chunk("sRGB", <<1>>),
        chunk("sBIT", <<8, 7, 6>>),
        chunk("cICP", <<9, 16, 0, 1>>),
        chunk(
          "mDCV",
          <<35_400::16, 14_600::16, 8500::16, 39_850::16, 6550::16, 2300::16, 15_635::16,
            16_450::16, 40_000_000::32, 5::32>>
        ),
        chunk("cLLI", <<10_000_000::32, 4_000_000::32>>),
        chunk("eXIf", exif)
      ])

    m = FormatParser.parse(bytes).intrinsics
    assert m.gamma == 0.45455
    assert m.chromaticity.white == %{x: 0.3127, y: 0.329}
    assert m.srgb_rendering_intent == 1
    assert m.significant_bits == %{red: 8, green: 7, blue: 6}
    assert m.cicp.transfer_function == 16
    assert m.mastering_display.red.x == 0.708
    assert m.mastering_display.max_luminance_cd_m2 == 4000.0
    assert m.mastering_display.min_luminance_cd_m2 == 0.0005

    assert m.content_light_level == %{
             max_content_light_level_cd_m2: 1000.0,
             max_frame_average_light_level_cd_m2: 400.0
           }

    assert m.exif == exif

    assert FormatParser.parse(
             png([chunk("iCCP", <<"Example", 0, 0, :zlib.compress(icc)::binary>>)])
           ).intrinsics.icc_profile ==
             %{name: "Example", data: icc}
  end

  test "palette, transparency, significant bits, histogram, background and suggested palettes" do
    m =
      FormatParser.parse(
        png(
          [
            chunk("sBIT", <<8, 8, 8>>),
            chunk("PLTE", <<255, 0, 0, 0, 255, 0>>),
            chunk("tRNS", <<0, 255>>),
            chunk("bKGD", <<1>>),
            chunk("hIST", <<12::16, 21::16>>),
            chunk("sPLT", <<"p8", 0, 8, 1, 2, 3, 4, 5::16>>),
            chunk("sPLT", <<"p16", 0, 16, 1::16, 2::16, 3::16, 4::16, 5::16>>)
          ],
          3
        )
      ).intrinsics

    assert m.palette == [{255, 0, 0}, {0, 255, 0}]
    assert m.transparency.alpha == [0, 255]
    assert m.background.palette_index == 1
    assert m.histogram == [12, 21]
    assert Enum.map(m.suggested_palettes, & &1.sample_depth) == [8, 16]

    assert hd(m.suggested_palettes).entries == [
             %{red: 1, green: 2, blue: 3, alpha: 4, frequency: 5}
           ]

    assert m.warnings == []
  end

  test "grayscale and truecolor transparency and background" do
    gray =
      FormatParser.parse(
        png([chunk("tRNS", <<42::16>>), chunk("bKGD", <<7::16>>), chunk("sBIT", <<8>>)], 0)
      ).intrinsics

    assert gray.transparency.gray == 42
    assert gray.background.gray == 7
    assert gray.significant_bits.gray == 8

    rgb =
      FormatParser.parse(
        png([chunk("tRNS", <<1::16, 2::16, 3::16>>), chunk("bKGD", <<4::16, 5::16, 6::16>>)])
      ).intrinsics

    assert rgb.transparency == %{red: 1, green: 2, blue: 3}
    assert rgb.background == %{red: 4, green: 5, blue: 6}

    assert FormatParser.parse(png([chunk("sBIT", <<8, 7>>)], 4)).intrinsics.significant_bits.alpha ==
             7

    assert FormatParser.parse(png([chunk("sBIT", <<8, 7, 6, 5>>)], 6)).intrinsics.significant_bits.alpha ==
             5
  end

  test "APNG animation and frame metadata without decoding image data" do
    frame = fn seq, num, den ->
      chunk("fcTL", <<seq::32, 2::32, 2::32, 0::32, 0::32, num::16, den::16, 0, 0>>)
    end

    bytes = png([chunk("acTL", <<2::32, 0::32>>), frame.(0, 10, 0)])

    bytes =
      binary_part(bytes, 0, byte_size(bytes) - 12) <>
        frame.(1, 1, 2) <> chunk("fdAT", <<2::32, "compressed pixels">>) <> chunk("IEND", <<>>)

    m = FormatParser.parse(bytes).intrinsics
    assert m.animation.num_frames == 2
    assert m.animation.loops_forever
    assert m.animation.actual_frames == 2
    assert m.animation.default_image_is_first_frame
    assert_in_delta m.animation.duration_seconds, 0.6, 0.0001
    assert Enum.map(m.frames, & &1.delay_seconds) == [0.1, 0.5]
    assert m.frame_data == [%{sequence_number: 2, compressed_bytes: 17}]
  end

  test "unknown chunks preserve bounded opaque metadata" do
    m = FormatParser.parse(png([chunk("vpAg", <<0, 1, 2>>)])).intrinsics
    assert m.unknown_chunks == [%{type: "vpAg", data: <<0, 1, 2>>}]
  end

  test "registered PNG extensions and legacy GIF data" do
    m =
      FormatParser.parse(
        png([
          chunk("oFFs", <<-5::signed-32, 10::signed-32, 1>>),
          chunk("pCAL", <<"Temp", 0, 0::signed-32, 255::signed-32, 0, 2, "K", 0, "0", 0, "1e2">>),
          chunk("sCAL", <<1, "1e-10", 0, ".5">>),
          chunk("sTER", <<1>>),
          chunk("gIFg", <<2, 1, 123::16>>),
          chunk("gIFx", <<"NETSCAPE", "2.0", 1, 2, 3>>),
          chunk(
            "gIFt",
            <<-1::signed-32, 2::signed-32, 16::32, 8::32, 4, 5, 1, 2, 3, 4, 5, 6, "hello">>
          ),
          chunk("dSIG", <<1, 2, 3>>),
          chunk("fRAc", <<4, 5, 6>>)
        ])
      ).intrinsics

    assert m.offset == %{x: -5, y: 10, unit: :micrometer}
    assert m.calibration.parameters == ["0", "1e2"]
    assert m.calibration.unit == "K"
    assert m.subject_scale == %{unit: :meter, pixel_width: "1e-10", pixel_height: ".5"}
    assert m.stereo_mode == :diverging_fuse
    assert m.gif_control == [%{disposal_method: 2, user_input_flag: 1, delay_centiseconds: 123}]
    assert hd(m.gif_application).identifier == "NETSCAPE"
    assert hd(m.gif_text).foreground == {1, 2, 3}
    assert hd(m.gif_text).data == "hello"
    assert m.digital_signatures == [<<1, 2, 3>>]
    assert m.fractal_parameters == [<<4, 5, 6>>]
  end

  test "malformed and truncated input never raises" do
    assert FormatParser.parse(@signature) == {:error, "Unknown"}
    assert FormatParser.parse(@signature <> header(3, 16)) == {:error, "Unknown"}
    source = png([chunk("tEXt", <<"A", 0, "value">>), chunk("gAMA", <<42::32>>)])

    for length <- 8..byte_size(source) do
      assert match?(%FormatParser.Image{}, FormatParser.parse(binary_part(source, 0, length))) or
               FormatParser.parse(binary_part(source, 0, length)) == {:error, "Unknown"}
    end

    bad = <<4::32, "gAMA", 2::32, 0::32>>

    m =
      FormatParser.parse(
        png([
          bad,
          chunk("pHYs", <<1>>),
          chunk("zTXt", <<"A", 0, 0, "invalid">>),
          chunk("gAMA", <<2::32>>)
        ])
      ).intrinsics

    assert {:crc_mismatch, "gAMA"} in m.warnings
    assert {:invalid_chunk, "pHYs"} in m.warnings
    assert {:invalid_compression, "zTXt"} in m.warnings
    assert m.gamma == 0.00002
  end

  test "invalid metadata lengths and arbitrary payloads do not crash PNG extraction" do
    types =
      ~w(PLTE tRNS bKGD hIST gAMA cHRM sRGB sBIT cICP mDCV cLLI pHYs tIME eXIf iCCP tEXt zTXt iTXt sPLT acTL fcTL fdAT oFFs pCAL sCAL sTER gIFg gIFx gIFt dSIG fRAc)

    for color <- [0, 2, 3, 4, 6], type <- types, length <- 0..32 do
      data = :binary.copy(<<255>>, length)

      assert %FormatParser.Image{format: :png} =
               FormatParser.parse(png([chunk(type, data)], color))
    end
  end

  test "bounded decompression stops metadata extraction after the budget is exhausted" do
    huge = :zlib.compress(:binary.copy("A", 17 * 1024 * 1024))

    m =
      FormatParser.parse(
        png([chunk("zTXt", <<"Comment", 0, 0, huge::binary>>), chunk("gAMA", <<100_000::32>>)])
      ).intrinsics

    assert {:metadata_limit_reached, "zTXt"} in m.warnings
    refute Map.has_key?(m, :text)
    assert {:metadata_limit_reached, "gAMA"} in m.warnings
    refute Map.has_key?(m, :gamma)
  end
end
