defmodule FormatParser.DDSTest do
  use ExUnit.Case, async: true
  import Bitwise

  defp dds(opts \\ []) do
    width = Keyword.get(opts, :width, 4)
    height = Keyword.get(opts, :height, 4)
    flags = Keyword.get(opts, :flags, 0x81007)
    pitch = Keyword.get(opts, :pitch, 8)
    depth = Keyword.get(opts, :depth, 0)
    mips = Keyword.get(opts, :mips, 0)
    pf_flags = Keyword.get(opts, :pf_flags, 4)
    fourcc = Keyword.get(opts, :fourcc, "DXT1")
    bpp = Keyword.get(opts, :bpp, 0)
    {r, g, b, a} = Keyword.get(opts, :masks, {0, 0, 0, 0})
    caps = Keyword.get(opts, :caps, 0x1000)
    caps2 = Keyword.get(opts, :caps2, 0)
    ext = Keyword.get(opts, :dx10, <<>>)
    payload = Keyword.get(opts, :payload, <<0::64>>)
    reserved = Keyword.get(opts, :reserved, <<0::352>>)

    <<"DDS ", 124::little-32, flags::little-32, height::little-32, width::little-32,
      pitch::little-32, depth::little-32, mips::little-32, reserved::binary-size(44),
      32::little-32, pf_flags::little-32, fourcc::binary-size(4), bpp::little-32, r::little-32,
      g::little-32, b::little-32, a::little-32, caps::little-32, caps2::little-32, 0::32, 0::32,
      0::32, ext::binary, payload::binary>>
  end

  defp dx10(format, dimension, misc, array, alpha),
    do:
      <<format::little-32, dimension::little-32, misc::little-32, array::little-32,
        alpha::little-32>>

  defp parse(opts), do: FormatParser.parse(dds(opts))
  defp meta(opts), do: parse(opts).intrinsics

  test "valid original 4x4 DXT1 fixture is recognized by the public entry point" do
    result = "priv/test.dds" |> File.read!() |> FormatParser.parse()
    m = result.intrinsics

    assert {result.format, result.nature, result.width_px, result.height_px} ==
             {:dds, :image, 4, 4}

    assert m.header_size == 124 and m.pixel_format.size == 32
    assert m.pixel_format.fourcc == "DXT1" and m.texture_format.compression == :bc1
    assert m.texture_format.name == "DXGI_FORMAT_BC1_UNORM"
    assert m.texture_format.bytes_per_block == 8 and m.texture_format.nominal_bits_per_pixel == 4
    assert m.resource_dimension == :texture_2d and m.mipmap_count == 1
    assert m.header_bytes == 128 and m.data_offset == 128
    assert m.expected_tight_payload_bytes == 8 and m.payload_bytes == 8
    assert [%{row_pitch_bytes: 8, slice_pitch_bytes: 8, volume_bytes: 8}] = m.mip_levels
    assert m.warnings == []
  end

  test "legacy DXT mip chain rounds each tiny level to a full block" do
    m =
      meta(
        width: 8,
        height: 8,
        mips: 4,
        pitch: 32,
        flags: 0xA1007,
        caps: 0x401008,
        payload: :binary.copy(<<0>>, 56)
      )

    assert m.declared_mipmap_count == 4 and m.mipmap_count == 4
    assert m.declared_linear_size == 32 and m.declared_pitch_bytes == nil

    assert Enum.map(m.mip_levels, &{&1.width, &1.height, &1.slice_pitch_bytes}) ==
             [{8, 8, 32}, {4, 4, 8}, {2, 2, 8}, {1, 1, 8}]

    assert m.expected_tight_payload_bytes == 56 and m.subresource_count == 4
    assert :mipmap in m.caps_names and :mipmap_count in m.flag_names
    assert m.warnings == []
  end

  test "legacy masks, DXT2/4 alpha mode, numeric FourCC and paletted payload" do
    m =
      meta(
        pf_flags: 0x41,
        fourcc: <<0::32>>,
        bpp: 32,
        masks: {0xFF, 0xFF00, 0xFF0000, 0xFF000000},
        flags: 0x100F,
        pitch: 16,
        payload: <<0::512>>
      )

    assert m.pixel_format.masks.alpha == 0xFF000000
    assert m.texture_format.name == "DXGI_FORMAT_R8G8B8A8_UNORM"
    assert m.declared_pitch_bytes == 16 and m.expected_tight_payload_bytes == 64
    assert :alpha_pixels in m.pixel_format.flag_names
    assert m.warnings == []

    for code <- ["DXT2", "DXT4"] do
      m = meta(fourcc: code, payload: <<0::128>>)
      assert m.alpha_mode == :premultiplied and m.expected_tight_payload_bytes == 16
    end

    m = meta(fourcc: <<113::little-32>>, payload: <<0::1024>>)
    assert m.pixel_format.fourcc_code == 113
    assert m.texture_format.legacy_name == "D3DFMT_A16B16G16R16F"
    assert m.texture_format.ambiguous_numeric_fourcc
    assert :ambiguous_numeric_fourcc in m.warnings

    palette = <<0x11223344::little-32, 0::8160>>
    m = meta(pf_flags: 0x20, bpp: 8, fourcc: <<0::32>>, payload: palette <> <<0::128>>)
    assert m.texture_format.name == "P8"
    assert m.palette.entry_count == 256 and hd(m.palette.entries) == 0x11223344

    assert m.data_offset == 1152 and m.payload_bytes == 16 and
             m.expected_tight_payload_bytes == 16
  end

  test "legacy partial cube map keeps exact face flags" do
    m = meta(fourcc: "DXT5", mips: 2, caps2: 0x200 ||| 0x400 ||| 0x8000, payload: <<0::512>>)
    assert m.cubemap and m.cubemap_faces == [:positive_x, :negative_z]
    assert m.face_count == 2 and m.array_size == 1 and m.array_surfaces == 2
    assert m.expected_tight_payload_bytes == 64 and m.subresource_count == 4
    assert m.warnings == []
  end

  test "DX10 BC7 cube array, sRGB format, alpha mode and 148-byte header" do
    result =
      parse(
        width: 8,
        height: 8,
        mips: 4,
        fourcc: "DX10",
        dx10: dx10(99, 3, 4, 2, 1),
        payload: :binary.copy(<<0>>, 1344)
      )

    m = result.intrinsics
    assert {result.width_px, result.height_px} == {8, 8}
    assert m.dx10.dxgi_format == 99 and m.dx10.resource_dimension_code == 3
    assert m.texture_format.name == "DXGI_FORMAT_BC7_UNORM_SRGB"
    assert m.texture_format.compression == :bc7 and m.alpha_mode == :straight
    assert m.array_size == 2 and m.face_count == 6 and m.array_surfaces == 12
    assert m.subresource_count == 48 and m.header_bytes == 148 and m.data_offset == 148
    assert m.expected_tight_payload_bytes == 1344 and m.warnings == []
  end

  test "legacy and DX10 3D volume mip depth shrinks independently" do
    legacy =
      meta(
        width: 8,
        height: 4,
        depth: 4,
        mips: 4,
        caps2: 0x200000,
        pf_flags: 0x41,
        fourcc: <<0::32>>,
        bpp: 32,
        masks: {0xFF, 0xFF00, 0xFF0000, 0xFF000000},
        payload: :binary.copy(<<0>>, 588)
      )

    modern =
      meta(
        width: 8,
        height: 4,
        depth: 4,
        mips: 4,
        fourcc: "DX10",
        dx10: dx10(28, 4, 0, 1, 3),
        payload: :binary.copy(<<0>>, 588)
      )

    for m <- [legacy, modern] do
      assert m.resource_dimension == :texture_3d and m.depth == 4

      assert Enum.map(m.mip_levels, &{&1.width, &1.height, &1.depth, &1.volume_bytes}) ==
               [{8, 4, 4, 512}, {4, 2, 2, 64}, {2, 1, 1, 8}, {1, 1, 1, 4}]

      assert m.expected_tight_payload_bytes == 588 and m.subresource_count == 4
      assert m.warnings == []
    end
  end

  test "DX10 1D arrays and packed or planar pitch layouts" do
    m =
      meta(width: 16, height: 1, fourcc: "DX10", dx10: dx10(61, 2, 0, 3, 0), payload: <<0::384>>)

    assert m.resource_dimension == :texture_1d and m.expected_tight_payload_bytes == 48
    assert m.array_surfaces == 3

    for {code, pitch, slice} <- [
          {107, 8, 32},
          {108, 16, 64},
          {103, 4, 24},
          {104, 8, 48},
          {110, 4, 32},
          {130, 4, 32}
        ] do
      m = meta(fourcc: "DX10", dx10: dx10(code, 3, 0, 1, 0), payload: :binary.copy(<<0>>, slice))
      assert [%{row_pitch_bytes: ^pitch, slice_pitch_bytes: ^slice}] = m.mip_levels
      assert m.expected_tight_payload_bytes == slice
    end
  end

  test "all published DXGI enumeration names are available, even opaque storage types" do
    for code <- Enum.to_list(0..115) ++ [130, 131, 132, 189, 190, 191, 0xFFFFFFFF] do
      m = meta(fourcc: "DX10", dx10: dx10(code, 3, 0, 1, 0))
      assert m.dx10.dxgi_format == code
      assert String.starts_with?(m.texture_format.name, "DXGI_FORMAT_")
      assert [%{width: 4, height: 4}] = m.mip_levels
    end

    m = meta(fourcc: "DX10", dx10: dx10(189, 3, 0, 1, 0))
    assert m.texture_format.name == "DXGI_FORMAT_SAMPLER_FEEDBACK_MIN_MIP_OPAQUE"
    assert m.expected_tight_payload_bytes == nil
    assert [%{row_pitch_bytes: nil, slice_pitch_bytes: nil}] = m.mip_levels
    assert :storage_layout_not_available in m.warnings

    m = meta(fourcc: "TEST")
    assert m.pixel_format.fourcc == "TEST" and m.texture_format.name == nil
    assert :unknown_texture_format in m.warnings and m.expected_tight_payload_bytes == nil
    assert m.subresource_count == 1
  end

  test "rejects malformed length and signatures, and bounds impossible mip counts" do
    file = dds(fourcc: "DX10", dx10: dx10(98, 3, 0, 1, 0))

    for size <- 4..147 do
      assert FormatParser.parse(binary_part(file, 0, size)) == {:error, "Unknown"}
    end

    <<"DDS ", _::32, rest::binary>> = dds()
    assert FormatParser.parse(<<"DDS ", 123::little-32, rest::binary>>) == {:error, "Unknown"}
    <<prefix::binary-size(76), _::32, suffix::binary>> = dds()

    assert FormatParser.parse(<<prefix::binary, 31::little-32, suffix::binary>>) ==
             {:error, "Unknown"}

    m =
      meta(
        width: 0xFFFFFFFF,
        height: 0xFFFFFFFF,
        mips: 0xFFFFFFFF,
        fourcc: "DX10",
        dx10: dx10(98, 3, 0, 0xFFFFFFFF, 0)
      )

    assert m.mipmap_count == 0xFFFFFFFF and m.mip_levels == []
    assert :invalid_mipmap_count in m.warnings

    m = meta(fourcc: "DX10", dx10: dx10(71, 4, 4, 0, 7))
    assert :invalid_array_size in m.warnings and :reserved_alpha_mode in m.warnings
    assert :invalid_resource_geometry in m.warnings
    assert :invalid_volume_depth in m.warnings
  end
end
