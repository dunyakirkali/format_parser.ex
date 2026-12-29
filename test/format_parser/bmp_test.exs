defmodule FormatParser.BMPTest do
  use ExUnit.Case, async: true

  defp bmp(dib, extra \\ <<>>, pixels \\ <<>>, tail \\ <<>>) do
    offset = 14 + byte_size(dib) + byte_size(extra)
    size = offset + byte_size(pixels) + byte_size(tail)

    <<"BM", size::little-32, 0::16, 0::16, offset::little-32, dib::binary, extra::binary,
      pixels::binary, tail::binary>>
  end

  defp info(size, w, h, bpp, comp, image_size, colors \\ 0) do
    <<size::little-32, w::little-signed-32, h::little-signed-32, 1::little-16, bpp::little-16,
      comp::little-32, image_size::little-32, 2835::little-signed-32, -20::little-signed-32,
      colors::little-32, 0::little-32>>
  end

  defp masks(r, g, b, a), do: <<r::little-32, g::little-32, b::little-32, a::little-32>>
  defp rgb565, do: <<0xF800::little-32, 0x07E0::little-32, 0x001F::little-32>>

  defp v4_color(space) do
    endpoints = <<1_073_741_824::little-signed-32, -536_870_912::little-signed-32, 0::32, 0::192>>

    <<masks(0xFF0000, 0xFF00, 0xFF, 0xFF000000)::binary, space::little-32, endpoints::binary,
      65_536::little-32, 131_072::little-32, 196_608::little-32>>
  end

  defp v5(space, profile_offset, profile_size) do
    info(124, 1, 1, 32, 3, 4) <>
      v4_color(space) <>
      <<4::little-32, profile_offset::little-32, profile_size::little-32, 0::32>>
  end

  defp icc do
    <<132::32, 0::32, 0x04300000::32, "mntr", "RGB ", "XYZ ", 2026::16, 12::16, 26::16, 12::16,
      0::16, 0::16, "acsp", 0::92*8>>
  end

  test "real Windows bitmap fixture preserves dimensions and derives pixel row layout" do
    result = "priv/test.bmp" |> File.read!() |> FormatParser.parse()
    m = result.intrinsics
    assert {result.format, result.width_px, result.height_px} == {:bmp, 124, 124}
    assert m.header_type == :bitmap_info
    assert m.bits_per_pixel == 24 and m.planes == 1
    assert m.row_order == :bottom_up and m.compression == :rgb
    assert m.row_stride_bytes == 372 and m.calculated_image_bytes == 46_128
    assert m.pixel_data_offset == 54 and m.pixel_data_size == 46_128
    assert m.palette == [] and m.warnings == []
  end

  test "12-byte core header uses RGB triples and unsigned dimensions" do
    dib = <<12::little-32, 3::little-16, 2::little-16, 1::little-16, 4::little-16>>
    table = Enum.map_join(0..15, &<<&1, &1 + 1, &1 + 2>>)
    result = bmp(dib, table, <<0::64>>) |> FormatParser.parse()
    m = result.intrinsics
    assert {result.width_px, result.height_px} == {3, 2}
    assert m.header_type == :bitmap_core
    assert m.palette_entry_bytes == 3 and m.palette_count == 16
    assert hd(m.palette) == %{red: 2, green: 1, blue: 0}
    assert m.row_stride_bytes == 4 and m.pixel_data_size == 8
    assert m.warnings == []
  end

  test "signed Windows height is top-down, and V1 bitfields follow the header before palette" do
    table = <<1, 2, 3, 4, 5, 6, 7, 8>>
    dib = info(40, 3, -2, 16, 3, 0, 2)
    result = bmp(dib, rgb565() <> table, <<0::128>>) |> FormatParser.parse()
    m = result.intrinsics
    assert {result.width_px, result.height_px} == {3, 2}
    assert m.signed_height == -2 and m.row_order == :top_down
    assert m.row_stride_bytes == 8 and m.calculated_image_bytes == 16
    assert m.x_pixels_per_meter == 2835 and m.y_pixels_per_meter == -20
    assert m.compression == :bitfields and m.mask_location == :after_header
    assert m.color_masks == %{red: 0xF800, green: 0x07E0, blue: 0x001F, alpha: nil}
    assert m.palette_offset == 66 and m.palette_count == 2
    assert hd(m.palette) == %{red: 3, green: 2, blue: 1, reserved: 4}
    assert m.warnings == []
  end

  test "V2 and V3 inline masks and Windows CE-style alpha masks" do
    for {header, extra, expected_type, alpha} <- [
          {info(52, 1, 1, 16, 3, 4) <> rgb565(), <<>>, :bitmap_v2, nil},
          {info(56, 1, 1, 32, 3, 4) <> masks(0xFF0000, 0xFF00, 0xFF, 0xFF000000), <<>>,
           :bitmap_v3, 0xFF000000},
          {info(40, 1, 1, 32, 6, 4), masks(0xFF0000, 0xFF00, 0xFF, 0xFF000000), :bitmap_info,
           0xFF000000}
        ] do
      m = bmp(header, extra, <<0::32>>) |> FormatParser.parse() |> Map.fetch!(:intrinsics)
      assert m.header_type == expected_type and m.color_masks.alpha == alpha
      assert m.palette == [] and m.warnings == []
    end

    m =
      bmp(info(40, 1, 1, 16, 0, 4), <<>>, <<0::32>>)
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert m.default_color_masks == %{red: 0x7C00, green: 0x03E0, blue: 0x001F, alpha: nil}
    refute Map.has_key?(m, :color_masks)
  end

  test "V4 fixed-point XYZ endpoints, gamma and color space" do
    dib = info(108, 1, 1, 32, 3, 4) <> v4_color(0)
    m = bmp(dib, <<>>, <<0::32>>) |> FormatParser.parse() |> Map.fetch!(:intrinsics)
    assert m.header_type == :bitmap_v4 and m.color_space == :calibrated_rgb
    assert m.cie_xyz_endpoints.red.x == {1_073_741_824, 1_073_741_824}
    assert m.cie_xyz_endpoints.red.y == {-536_870_912, 1_073_741_824}
    assert m.gamma == %{red: {65_536, 65_536}, green: {131_072, 65_536}, blue: {196_608, 65_536}}
    assert m.warnings == []
  end

  test "V5 ICC offsets are relative to the DIB header and linked paths are opaque" do
    profile = icc()
    file = bmp(v5(0x4D424544, 128, byte_size(profile)), <<>>, <<0::32>>, profile)
    m = FormatParser.parse(file).intrinsics
    assert m.header_type == :bitmap_v5 and m.color_space == :profile_embedded
    assert m.rendering_intent == :perceptual and m.profile_data_offset == 128
    assert m.pixel_bytes_available == 4

    assert %{type: :embedded, offset: 142, data: ^profile, decoded: {:ok, %{color_space: "RGB "}}} =
             m.color_profile

    assert m.warnings == []

    name = <<"\\\\example.invalid\\profiles\\color.icc", 0>>

    m =
      bmp(v5(0x4C494E4B, 128, byte_size(name)), <<>>, <<0::32>>, name)
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert %{type: :linked, data: ^name, filename: <<"\\\\example.invalid\\profiles\\color.icc">>} =
             m.color_profile

    assert m.warnings == []
  end

  test "OS/2 full and shortened headers distinguish OS/2 compression from Windows" do
    dib =
      <<64::little-32, 16::little-32, 1::little-32, 1::little-16, 1::little-16, 3::little-32,
        4::little-32, 100::little-32, 200::little-32, 2::little-32, 1::little-32, 0::16, 0::16,
        0::16, 2::little-16, 10::little-32, 11::little-32, 0::32, 42::little-32>>

    m =
      bmp(dib, <<0::32, 0xFFFFFF00::32>>, <<0::32>>)
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert m.header_type == :os2_bitmap_v2 and m.compression == :huffman_1d
    assert m.os2.rendering == 2 and m.os2.halftone_size_1 == 10 and m.os2.identifier == 42
    assert m.x_pixels_per_meter == 100 and m.y_pixels_per_meter == 200
    assert m.palette_count == 2 and m.row_stride_bytes == nil and m.warnings == []

    short = <<16::little-32, 1::little-32, 1::little-32, 1::little-16, 24::little-16>>
    m = bmp(short, <<>>, <<0::32>>) |> FormatParser.parse() |> Map.fetch!(:intrinsics)
    assert m.header_type == :os2_bitmap_v2 and m.compression == :rgb and m.image_size == 0
    assert m.row_stride_bytes == 4 and m.warnings == []
  end

  test "embedded JPEG and PNG use the existing bounded metadata readers" do
    # Fixture dimensions independently checked with macOS sips.
    for {path, compression, format, width, height} <- [
          {"priv/test.jpg", 4, :jpg, 313, 234},
          {"priv/test.png", 5, :png, 300, 300}
        ] do
      pixels = File.read!(path)

      file =
        bmp(
          info(40, width, height, 0, compression, byte_size(pixels)),
          <<>>,
          pixels
        )

      m = FormatParser.parse(file).intrinsics
      assert m.embedded_image.format == format
      assert m.embedded_image.width_px == width
      assert m.embedded_image.height_px == height
      assert m.warnings == []
    end
  end

  test "invalid bitfields are diagnosed and compressed BMPs preserve numeric compression" do
    invalid_masks = <<0x10001::little-32, 1::little-32, 0::little-32>>

    m =
      bmp(info(40, 1, 1, 16, 3, 4), invalid_masks, <<0::32>>)
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert :empty_color_mask in m.warnings
    assert :overlapping_color_masks in m.warnings
    assert :color_mask_outside_bit_depth in m.warnings
    assert :noncontiguous_color_mask in m.warnings

    m =
      bmp(info(40, 1, 1, 4, 2, 4), :binary.copy(<<0::32>>, 16), <<0::32>>)
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert m.compression == :rle4 and m.row_stride_bytes == nil and m.palette_count == 16

    m =
      bmp(info(40, 1, 1, 24, 99, 4), <<>>, <<0::32>>)
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert m.compression == :unknown and m.compression_code == 99
    assert :unknown_compression in m.warnings
  end

  test "V5 profile before pixels remains bounded by the palette and pixel offset" do
    profile = icc()

    m =
      bmp(v5(0x4D424544, 124, byte_size(profile)), profile, <<0::32>>)
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert m.color_profile.offset == 138
    assert {:ok, _} = m.color_profile.decoded
    assert m.pixel_bytes_available == 4 and m.warnings == []
  end

  test "malformed and truncated headers, profiles, palettes and pixel data are bounded" do
    file = bmp(info(40, 3, -2, 24, 0, 0), <<>>, <<0::192>>)

    for size <- 2..(byte_size(file) - 1) do
      result = FormatParser.parse(binary_part(file, 0, size))
      assert result == {:error, "Unknown"} or result.intrinsics.warnings != []
    end

    m = FormatParser.parse(file <> "trailing").intrinsics
    assert m.trailing_bytes == 8 and :trailing_file_data in m.warnings
    m = bmp(<<0xFFFFFFFF::little-32>>) |> FormatParser.parse() |> Map.fetch!(:intrinsics)
    assert :dib_size_limit_reached in m.warnings
    m = bmp(<<18::little-32, 0::112>>) |> FormatParser.parse() |> Map.fetch!(:intrinsics)
    assert :unknown_dib_header in m.warnings

    m =
      bmp(info(40, 1, 1, 16, 3, 4), <<>>, <<0::32>>)
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert :truncated_color_masks in m.warnings
    assert :invalid_pixel_data_offset in m.warnings

    m =
      bmp(v5(0x4D424544, 124, 132), <<>>, <<0::32>>, icc())
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert :overlapping_profile_reference in m.warnings
    assert m.color_profile == nil

    m =
      bmp(info(40, 1, 1, 24, 0, 0, 4097), :binary.copy(<<0::32>>, 4097), <<0::32>>)
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert m.declared_palette_count == 4097 and m.palette_count == 4096
    assert :palette_limit_reached in m.warnings
  end
end
