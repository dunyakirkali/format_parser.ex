defmodule FormatParser.ICOTest do
  use ExUnit.Case, async: true

  defp container(entries, type \\ 1) do
    first = 6 + 16 * length(entries)

    {directory, _} =
      Enum.map_reduce(entries, first, fn {w, h, colors, a, b, payload}, offset ->
        entry =
          <<w, h, colors, 0, a::little-16, b::little-16, byte_size(payload)::little-32,
            offset::little-32>>

        {entry, offset + byte_size(payload)}
      end)

    IO.iodata_to_binary([
      <<0::16, type::little-16, length(entries)::little-16>>,
      directory,
      Enum.map(entries, &elem(&1, 5))
    ])
  end

  defp chunk(type, data) do
    <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>
  end

  defp png(w, h) do
    <<0x89, "PNG", 13, 10, 26, 10>> <>
      chunk("IHDR", <<w::32, h::32, 8, 6, 0, 0, 0>>) <>
      chunk("tEXt", <<"Author", 0, "Example">>) <> chunk("IEND", <<>>)
  end

  defp dib(w, height, bpp, colors, compression \\ 0) do
    <<40::little-32, w::little-signed-32, height::little-signed-32, 1::little-16, bpp::little-16,
      compression::little-32, 0::32, 2835::little-32, 2835::little-32, colors::little-32, 0::32>>
  end

  test "existing ICO has nine ordered resolutions, PNG and DIB images" do
    image = FormatParser.parse(File.read!("priv/test.ico"))
    assert {image.format, image.width_px, image.height_px} == {:ico, 256, 256}
    assert image.intrinsics.declared_image_count == 9
    assert image.intrinsics.color_planes == 1
    assert image.intrinsics.bits_per_pixel == 32
    [first, second | rest] = image.intrinsics.entries
    assert first.encoding == :png
    assert first.image_metadata.alpha_channel
    assert first.image_metadata.bits_per_pixel == 32
    assert first.data_offset == 150
    assert second.encoding == :dib
    assert second.image_metadata.signed_height == 256
    assert second.image_metadata.height_px == 128
    assert second.image_metadata.xor_bitmap.expected_bytes == 65_536
    assert second.image_metadata.and_mask.expected_bytes == 2048
    assert second.image_metadata.and_mask.present
    assert Enum.map(rest, & &1.width_px) == [96, 72, 64, 48, 32, 24, 16]
    assert Enum.all?(image.intrinsics.entries, &(&1.warnings == []))
  end

  test "existing CUR supplies correct cursor hotspot and actual image height" do
    image = FormatParser.parse(File.read!("priv/test.cur"))
    assert {image.format, image.width_px, image.height_px} == {:cur, 32, 32}
    assert image.intrinsics.hotspot_horizontal_coords == 0
    assert image.intrinsics.hotspot_vertical_coords == 0
    [entry] = image.intrinsics.entries
    assert entry.image_metadata.signed_height == 64
    assert entry.image_metadata.xor_bitmap.expected_bytes == 4096
    assert entry.image_metadata.and_mask.expected_bytes == 128
  end

  test "embedded PNG metadata and DIB palette, stride and mask metadata" do
    palette = <<0, 0, 0, 0, 255, 255, 255, 0>>
    mono = dib(17, 4, 1, 2) <> palette <> :binary.copy(<<0>>, 16)

    image =
      FormatParser.parse(container([{16, 16, 0, 1, 32, png(16, 16)}, {17, 2, 2, 1, 1, mono}]))

    [a, b] = image.intrinsics.entries
    assert a.image_metadata.width_px == 16
    assert a.image_metadata.height_px == 16
    assert a.image_metadata.bits_per_pixel == 32
    assert [%{keyword: "Author", value: "Example"}] = a.image_metadata.text
    assert b.image_metadata.palette_count == 2

    assert b.image_metadata.palette == [
             %{red: 0, green: 0, blue: 0, reserved: 0},
             %{red: 255, green: 255, blue: 255, reserved: 0}
           ]

    assert b.image_metadata.xor_bitmap == %{
             offset: 48,
             stride_bytes: 4,
             expected_bytes: 8,
             available_bytes: 8
           }

    assert b.image_metadata.and_mask.offset == 56
    assert b.image_metadata.and_mask.present
  end

  test "cursor hotspot values are little-endian and checked against dimensions" do
    raw = container([{0, 0, 0, 129, 128, png(256, 256)}, {16, 16, 0, 256, 265, png(16, 16)}], 2)
    image = FormatParser.parse(raw)
    assert image.width_px == 256
    assert image.intrinsics.hotspot_horizontal_coords == 129
    assert image.intrinsics.hotspot_vertical_coords == 128
    [first, second] = image.intrinsics.entries
    assert first.warnings == []
    assert second.hotspot_horizontal_coords == 256
    assert second.hotspot_vertical_coords == 265
    assert :hotspot_out_of_bounds in second.warnings
  end

  test "external bitfield masks precede pixel layout" do
    payload =
      dib(2, 4, 16, 0, 3) <>
        <<0xF800::little-32, 0x07E0::little-32, 0x001F::little-32>> <> :binary.copy(<<0>>, 16)

    [entry] = FormatParser.parse(container([{2, 2, 0, 1, 16, payload}])).intrinsics.entries
    assert entry.image_metadata.mask_location == :after_header

    assert entry.image_metadata.color_masks == %{
             red: 0xF800,
             green: 0x07E0,
             blue: 0x001F,
             alpha: nil
           }

    assert entry.image_metadata.xor_bitmap.offset == 52
    assert entry.image_metadata.and_mask.offset == 60
    assert entry.warnings == []
  end

  test "legacy BITMAPCOREHEADER palette entries are three bytes" do
    payload =
      <<12::little-32, 2::little-16, 4::little-16, 1::little-16, 1::little-16, 0, 0, 0, 255, 255,
        255>> <> :binary.copy(<<0>>, 16)

    [entry] = FormatParser.parse(container([{2, 2, 2, 1, 1, payload}])).intrinsics.entries
    assert entry.image_metadata.header_type == :bitmap_core

    assert entry.image_metadata.palette == [
             %{red: 0, green: 0, blue: 0},
             %{red: 255, green: 255, blue: 255}
           ]

    assert entry.image_metadata.xor_bitmap.offset == 18
  end

  defp v5_payload(space, profile, offset) do
    <<_::little-32, info::binary>> = dib(1, 2, 32, 0)

    header =
      <<124::little-32, info::binary, 0xFF0000::little-32, 0xFF00::little-32, 0xFF::little-32,
        0xFF000000::little-32, space::little-32, 0::size(48 * 8), 4::little-32, offset::little-32,
        byte_size(profile)::little-32, 0::32>>

    header <> <<0::64>> <> profile
  end

  test "V5 color profiles are bounded and linked filenames remain opaque" do
    profile =
      <<132::32, 0::32, 0x04300000::32, "mntr", "RGB ", "XYZ ", 2026::16, 12::16, 26::16, 12::16,
        0::16, 0::16, "acsp", 0::size(92 * 8)>>

    [entry] =
      FormatParser.parse(container([{1, 1, 0, 1, 32, v5_payload(0x4D424544, profile, 132)}])).intrinsics.entries

    assert %{type: :embedded, offset: 132, data: ^profile, decoded: {:ok, %{color_space: "RGB "}}} =
             entry.image_metadata.color_profile

    assert entry.warnings == []

    name = <<"opaque-profile.icc", 0>>

    [entry] =
      FormatParser.parse(container([{1, 1, 0, 1, 32, v5_payload(0x4C494E4B, name, 132)}])).intrinsics.entries

    assert %{type: :linked, filename: "opaque-profile.icc", data: ^name} =
             entry.image_metadata.color_profile

    assert entry.warnings == []

    [entry] =
      FormatParser.parse(container([{1, 1, 0, 1, 32, v5_payload(0x4D424544, profile, 130)}])).intrinsics.entries

    assert is_nil(entry.image_metadata.color_profile)
    assert :invalid_or_excessive_profile_range in entry.warnings
  end

  test "directory and payload dimensions stay separate and missing masks are reported" do
    payload = dib(16, 32, 32, 0) <> :binary.copy(<<0>>, 1024)
    image = FormatParser.parse(container([{32, 32, 0, 1, 24, payload}]))
    [entry] = image.intrinsics.entries
    assert image.width_px == 32
    assert entry.image_metadata.width_px == 16
    assert entry.image_metadata.height_px == 16
    assert :payload_dimension_mismatch in entry.warnings
    assert :payload_bit_depth_mismatch in entry.warnings
    assert :missing_and_mask in entry.warnings
    refute entry.image_metadata.and_mask.present
  end

  test "overlapping and out-of-bounds payloads are diagnosed" do
    data = png(16, 16)
    bytes = byte_size(data)
    dir = <<16, 16, 0, 0, 1::little-16, 32::little-16, bytes::little-32, 38::little-32>>
    full = <<0::16, 1::little-16, 2::little-16, dir::binary, dir::binary, data::binary>>
    meta = FormatParser.parse(full).intrinsics
    assert {:overlapping_payload, 1} in meta.warnings
    assert Enum.all?(meta.entries, & &1.payload_valid)

    <<head::binary-size(18), _offset::32, tail::binary>> = full

    [first, _] =
      FormatParser.parse(<<head::binary, 5::little-32, tail::binary>>).intrinsics.entries

    refute first.payload_valid
    assert :invalid_payload_range in first.warnings
  end

  test "truncation, invalid directory and unknown payload never crash" do
    full = container([{16, 16, 0, 1, 32, png(16, 16)}])

    for n <- 6..(byte_size(full) - 1) do
      assert %FormatParser.Image{format: :ico} = FormatParser.parse(binary_part(full, 0, n))
    end

    image = FormatParser.parse(<<0::16, 1::little-16, 0::little-16>>)
    assert :empty_directory in image.intrinsics.warnings
    assert is_nil(image.width_px)

    image = FormatParser.parse(<<0::16, 1::little-16, 65_535::little-16>>)
    assert :directory_entry_limit in image.intrinsics.warnings
    assert :truncated_directory in image.intrinsics.warnings

    [entry] =
      FormatParser.parse(container([{1, 1, 0, 1, 32, <<0xFFFFFFFF::little-32>>}])).intrinsics.entries

    assert entry.encoding == :unknown
    assert :invalid_dib_header in entry.warnings
  end

  test "nested PNG budget bounds repeated decompression" do
    image = FormatParser.parse(container(List.duplicate({16, 16, 0, 1, 32, png(16, 16)}, 9)))
    assert image.intrinsics.image_count == 9
    assert :png_entry_limit in List.last(image.intrinsics.entries).warnings
    assert is_nil(List.last(image.intrinsics.entries).image_metadata)
  end

  test "payload byte budget bounds large repeated ranges" do
    size = 9 * 1024 * 1024
    dir = <<1, 1, 0, 0, 1::little-16, 32::little-16, size::little-32, 38::little-32>>

    full =
      <<0::16, 1::little-16, 2::little-16, dir::binary, dir::binary>> <> :binary.copy(<<0>>, size)

    [first, second] = FormatParser.parse(full).intrinsics.entries
    assert :invalid_dib_header in first.warnings
    assert :payload_budget_exhausted in second.warnings
    assert is_nil(second.image_metadata)
  end
end
