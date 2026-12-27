defmodule FormatParser.JXLTest do
  use ExUnit.Case, async: true
  import Bitwise

  @signature <<12::32, "JXL ", 13, 10, 135, 10>>

  test "independent raw codestream has actual dimensions and RGB color metadata" do
    image = fixture("test-generated.jxl")
    assert %{format: :jxl, width_px: 96, height_px: 64} = image

    assert %{
             container: false,
             metadata_header_complete: true,
             xyb_encoded: false,
             bit_depth: %{bits_per_sample: 8},
             color_encoding: %{
               space: :rgb,
               white_point: :d65,
               primaries: :srgb,
               transfer_function: :srgb,
               rendering_intent: :perceptual
             },
             warnings: []
           } = image.intrinsics
  end

  test "independent alpha and grayscale codestreams expose channels and bit depth" do
    assert %{
             width_px: 13,
             height_px: 17,
             intrinsics: %{
               extra_channel_count: 1,
               extra_channels: [
                 %{type: :alpha, alpha_associated: false, bit_depth: %{bits_per_sample: 8}}
               ],
               warnings: []
             }
           } = fixture("test-generated-alpha.jxl")

    assert %{
             width_px: 15,
             height_px: 19,
             intrinsics: %{
               codestream_type: :whole,
               bit_depth: %{bits_per_sample: 16},
               color_encoding: %{space: :gray, primaries: nil},
               warnings: []
             }
           } = fixture("test-generated-gray.jxl")
  end

  test "independent animation exposes tick rate and looping" do
    assert %{
             width_px: 32,
             height_px: 24,
             intrinsics: %{
               animation: %{
                 ticks_per_second_numerator: 100,
                 ticks_per_second_denominator: 1,
                 loop_count: 0,
                 timecodes: false
               },
               warnings: []
             }
           } = fixture("test-generated-animation.jxl")
  end

  test "real fragmented container contains level, Exif and XML between fragments" do
    image = fixture("test-generated-container.jxl")
    assert %{width_px: 96, height_px: 64} = image

    assert %{
             container: true,
             codestream_complete: true,
             codestream_type: :fragmented,
             codestream_bytes: 46,
             fragments: [
               %{index: 0, last: false, byte_count: 7},
               %{index: 1, last: true, byte_count: 39}
             ],
             warnings: []
           } = image.intrinsics

    assert Enum.map(image.intrinsics.boxes, & &1.type) == [
             "JXL ",
             "ftyp",
             "jxll",
             "jxlp",
             "Exif",
             "xml ",
             "jxlp"
           ]

    assert [
             %{type: "jxll", level: 10},
             %{
               type: "Exif",
               tiff_offset: 0,
               exif: %{
                 directories: [
                   %{entries: [%{name: :image_description, value: "FormatParser JXL"}]}
                 ]
               }
             },
             %{type: "xml ", xml: xml}
           ] = image.intrinsics.metadata_boxes

    assert xml =~ "FormatParser test"
  end

  test "default fields, small dimensions, aspect ratios and explicit long sizes" do
    for {width, ratio} <- Enum.with_index([64, 76, 85, 96, 113, 80, 128], 1) do
      assert %{
               width_px: ^width,
               height_px: 64,
               intrinsics: %{
                 metadata_header_complete: true,
                 orientation: 1,
                 xyb_encoded: true,
                 color_encoding: %{rendering_intent: :relative}
               }
             } =
               FormatParser.parse(stream([{1, 1}, {7, 5}, {ratio, 3}, {1, 1}]))
    end

    # 513x8193 selects different explicit width and height field widths.
    assert %{width_px: 513, height_px: 8193, intrinsics: %{warnings: []}} =
             FormatParser.parse(
               stream([{0, 1}, {2, 2}, {8192, 18}, {0, 3}, {1, 2}, {512, 13}, {1, 1}])
             )
  end

  test "extended header, rotated display, optional sizes, animation, named channels, HDR and extension lengths" do
    fields =
      [
        # Size, non-default metadata, extra fields, orientation 6
        {1, 1},
        {7, 5},
        {4, 3},
        {0, 1},
        {1, 1},
        {5, 3},
        # Intrinsic 72x72, preview 32x32
        {1, 1},
        {1, 1},
        {8, 5},
        {1, 3},
        {1, 1},
        {0, 1},
        {0, 2},
        {31, 6},
        {1, 3},
        # Animation: 1000/1001 ticks, 2 loops, timecodes
        {1, 1},
        {1, 2},
        {1, 2},
        {1, 2},
        {2, 3},
        {1, 1},
        # 16-bit float, five exponent bits, buffer flag, 2 extra channels
        {1, 1},
        {1, 2},
        {4, 4},
        {0, 1},
        {2, 2},
        {0, 4},
        # Named associated alpha: 12 bits, no downsampling
        {0, 1},
        {0, 2},
        {0, 1},
        {2, 2},
        {0, 2},
        {1, 2},
        {3, 4},
        {?m, 8},
        {?a, 8},
        {?t, 8},
        {1, 1},
        # Spot color: 8 bits, empty name, RGB + solidity binary16
        {0, 1},
        {2, 2},
        {0, 4},
        {0, 1},
        {0, 2},
        {0, 2},
        {0, 2},
        {0x3C00, 16},
        {0, 16},
        {0x3800, 16},
        {0x3400, 16},
        # Non-XYB, explicit RGB, D65, P3, PQ, absolute rendering
        {0, 1},
        {0, 1},
        {0, 1},
        {0, 2},
        {1, 2},
        {2, 2},
        {9, 4},
        {0, 1},
        {2, 2},
        {14, 4},
        {2, 2},
        {1, 4},
        # Tone: 256 nits, 0 minimum, relative, 0.5 cutoff
        {0, 1},
        {0x5C00, 16},
        {0, 16},
        {1, 1},
        {0x3800, 16},
        # Extension mask 1, length 1, one opaque bit
        {1, 2},
        {0, 4},
        {1, 2},
        {0, 4},
        {1, 1}
      ]

    image = FormatParser.parse(stream(fields))
    assert %{width_px: 96, height_px: 64} = image

    assert %{
             orientation: 6,
             display_width_px: 64,
             display_height_px: 96,
             intrinsic_size: %{width_px: 72, height_px: 72},
             preview_size: %{width_px: 32, height_px: 32},
             animation: %{
               ticks_per_second_numerator: 1000,
               ticks_per_second_denominator: 1001,
               loop_count: 2,
               timecodes: true
             },
             bit_depth: %{floating_point: true, bits_per_sample: 16, exponent_bits: 5},
             extra_channel_count: 2,
             warnings: []
           } = image.intrinsics

    assert [
             %{
               type: :alpha,
               name: "mat",
               alpha_associated: true,
               bit_depth: %{bits_per_sample: 12}
             },
             %{
               type: :spot_color,
               spot_color: %{red: 1.0, green: green, blue: 0.5, solidity: 0.25}
             }
           ] = image.intrinsics.extra_channels

    assert green == 0.0

    assert %{primaries: :p3, transfer_function: :pq, rendering_intent: :absolute} =
             image.intrinsics.color_encoding

    assert %{intensity_target: 256.0, relative_to_max_display: true, linear_below: 0.5} =
             image.intrinsics.tone_mapping

    assert [%{index: 0, bit_length: 1}] = image.intrinsics.extensions
  end

  test "embedded ICC is identified without pretending to decode it" do
    # Size, metadata, extra-fields flag, depth, buffer, no extras, XYB, explicit color, ICC + gray, no extensions.
    fields = [
      {1, 1},
      {7, 5},
      {4, 3},
      {0, 1},
      {0, 1},
      {0, 1},
      {0, 2},
      {1, 1},
      {0, 2},
      {1, 1},
      {0, 1},
      {1, 1},
      {1, 2},
      {0, 2}
    ]

    assert %{
             intrinsics: %{
               color_encoding: %{space: :gray, icc_profile_present: true},
               warnings: []
             }
           } = FormatParser.parse(stream(fields))
  end

  test "extended and to-end boxes, frame index, compressed and opaque metadata" do
    raw = File.read!("priv/test-generated.jxl")
    frame_index = <<2, 100::32, 1::32, 10, 0, 1, 130, 1, 50, 2>>

    file =
      @signature <>
        ftyp(0) <>
        extended_box("jxlc", raw) <>
        box("jxli", frame_index) <>
        box("brob", <<"xml ", 1, 2, 3>>) <>
        box("jumb", <<1, 2>>) <> box("jbrd", <<3, 4>>) <> <<0::32, "abcd", 5, 6>>

    assert %{
             width_px: 96,
             intrinsics: %{
               codestream_complete: true,
               warnings: [],
               metadata_boxes: [index, compressed, jumb, reconstruction, unknown]
             }
           } = FormatParser.parse(file)

    assert %{
             frame_index: %{
               indexed_frame_count: 2,
               timebase_numerator: 100,
               entries: [
                 %{codestream_offset: 10, time_ticks: 0, frame_count: 1},
                 %{codestream_offset: 140, time_ticks: 50, frame_count: 2}
               ]
             }
           } = index

    assert %{compressed_type: "xml ", compressed_byte_count: 3, compression: :brotli} = compressed
    assert %{kind: :jumbf, raw: <<1, 2>>} = jumb
    assert %{kind: :jpeg_reconstruction, raw: <<3, 4>>} = reconstruction
    assert %{type: "abcd", raw: <<5, 6>>} = unknown
  end

  test "version one supports out-of-order fragments; version zero does not" do
    <<first::binary-size(7), rest::binary>> = File.read!("priv/test-generated.jxl")

    parts =
      box("jxlp", <<1::1, 1::31, rest::binary>>) <> box("jxlp", <<0::1, 0::31, first::binary>>)

    assert %{width_px: 96, intrinsics: %{codestream_complete: true, warnings: []}} =
             FormatParser.parse(@signature <> ftyp(1) <> parts)

    assert %{width_px: nil, intrinsics: %{codestream_complete: false, warnings: warnings}} =
             FormatParser.parse(@signature <> ftyp(0) <> parts)

    assert {:unexpected_fragment_index, 0} in warnings
  end

  test "missing final fragment preserves basic header and flags incomplete stream" do
    raw = File.read!("priv/test-generated.jxl")

    assert %{
             width_px: 96,
             intrinsics: %{codestream_complete: false, warnings: [:missing_final_fragment]}
           } =
             FormatParser.parse(@signature <> ftyp(0) <> box("jxlp", <<0::32, raw::binary>>))
  end

  test "invalid metadata offsets, ambiguous codestreams, and payload limits" do
    raw = File.read!("priv/test-generated.jxl")

    file =
      @signature <>
        ftyp(0) <>
        box("jxlc", raw) <>
        box("jxlp", <<0::32, raw::binary>>) <>
        box("Exif", <<99::32>>) <>
        box("jxli", <<255>>) <> box("brob", <<1>>) <> box("huge", :binary.copy(<<0>>, 1_048_577))

    image = FormatParser.parse(file)
    assert image.width_px == nil
    assert :ambiguous_codestream in image.intrinsics.warnings
    assert Enum.any?(image.intrinsics.warnings, &match?({:invalid_exif_offset, _}, &1))
    assert Enum.any?(image.intrinsics.warnings, &match?({:invalid_frame_index, _}, &1))
    assert Enum.any?(image.intrinsics.warnings, &match?({:invalid_brob_header, _}, &1))
    assert %{type: "huge", omitted: true} = List.last(image.intrinsics.metadata_boxes)
  end

  test "truncation and arbitrary bit patterns never raise" do
    for name <- [
          "test-generated.jxl",
          "test-generated-container.jxl",
          "test-generated-animation.jxl"
        ],
        data = File.read!("priv/" <> name),
        n <- 0..(byte_size(data) - 1) do
      FormatParser.parse(binary_part(data, 0, n))
    end

    for n <- 0..255 do
      assert %{format: :jxl} =
               FormatParser.parse(<<0xFF, 0x0A, :crypto.hash(:sha256, <<n::32>>)::binary>>)
    end
  end

  test "extra-channel and box count limits" do
    fields = [{1, 1}, {0, 5}, {1, 3}, {0, 1}, {0, 1}, {0, 1}, {0, 2}, {1, 1}, {3, 2}, {256, 12}]

    assert %{
             width_px: 8,
             intrinsics: %{metadata_header_complete: false, warnings: [:extra_channel_limit]}
           } = FormatParser.parse(stream(fields))

    assert %{intrinsics: %{warnings: warnings}} =
             FormatParser.parse(@signature <> :binary.copy(box("free", <<>>), 10_000))

    assert Enum.any?(warnings, &match?({:box_count_limit, _}, &1))
  end

  defp fixture(file), do: FormatParser.parse(File.read!("priv/" <> file))

  defp stream(fields) do
    {value, pos} =
      Enum.reduce(fields, {0, 0}, fn {v, width}, {acc, pos} ->
        {acc ||| v <<< pos, pos + width}
      end)

    size = div(pos + 7, 8) * 8
    <<0xFF, 0x0A, value::little-size(size)>>
  end

  defp ftyp(version), do: box("ftyp", <<"jxl ", version::32, "jxl ">>)
  defp box(type, data), do: <<byte_size(data) + 8::32, type::binary-size(4), data::binary>>

  defp extended_box(type, data),
    do: <<1::32, type::binary-size(4), byte_size(data) + 16::64, data::binary>>
end
