defmodule FormatParser.GIFTest do
  use ExUnit.Case, async: true

  defp gif(blocks, version \\ "89a") do
    palette = <<255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255>>

    IO.iodata_to_binary([
      <<"GIF", version::binary, 100::little-16, 80::little-16, 1::1, 7::3, 1::1, 1::3, 2, 49>>,
      palette,
      blocks,
      <<0x3B>>
    ])
  end

  defp subblocks(parts),
    do: IO.iodata_to_binary([Enum.map(parts, &<<byte_size(&1), &1::binary>>), <<0>>])

  defp image(x, y, w, h, packed, palette, payload) do
    <<0x2C, x::little-16, y::little-16, w::little-16, h::little-16, packed, palette::binary, 2,
      payload::binary>>
  end

  defp image, do: image(0, 0, 10, 10, 0, <<>>, subblocks([<<0x44, 1>>]))

  defp gce(disposal, delay, transparent, index, input \\ 0) do
    <<0x21, 0xF9, 4, 0::3, disposal::3, input::1, transparent::1, delay::little-16, index, 0>>
  end

  defp application(header, contents),
    do: <<0x21, 0xFF, 11, header::binary-size(11), contents::binary>>

  defp comment(parts), do: <<0x21, 0xFE, subblocks(parts)::binary>>

  defp profile do
    <<132::32, 0::32, 0x04300000::32, "mntr", "RGB ", "XYZ ", 2026::16, 12::16, 26::16, 12::16,
      0::16, 0::16, "acsp", 0::92*8>>
  end

  test "real GIF87a and GIF89a fixtures expose screen and compressed image data metadata" do
    for {path, version, w, h, colors, bytes} <- [
          {"priv/test.gif", "89a", 600, 600, 256, 36_309},
          {"priv/test_2.gif", "87a", 130, 42, 128, 1572}
        ] do
      result = path |> File.read!() |> FormatParser.parse()
      m = result.intrinsics
      assert {result.format, result.width_px, result.height_px} == {:gif, w, h}
      assert m.version == version
      assert m.global_color_count == colors
      assert m.frame_count == 1
      assert m.trailer_present and m.scan_complete
      assert m.warnings == []
      assert [%{image_data: %{payload_bytes: ^bytes, complete: true}}] = m.frames
      refute Map.has_key?(hd(m.frames).image_data, :data)
    end
  end

  test "logical screen, color tables, animation, frame offsets and GCE scope" do
    local = <<10, 20, 30, 40, 50, 60>>
    loop = application("NETSCAPE2.0", subblocks([<<1, 0::little-16>>, <<2, 256::little-32>>]))

    text =
      <<0x21, 0x01, 12, 4::little-16, 5::little-16, 30::little-16, 20::little-16, 8, 9, 1, 2,
        subblocks(["Hello ", "GIF"])::binary>>

    file =
      gif([
        loop,
        gce(2, 7, 1, 1, 1),
        comment(["before ", "frame"]),
        image(2, 3, 20, 30, 0xE0, local, subblocks([<<1, 2, 3>>, <<4>>])),
        gce(3, 5, 0, 3),
        text,
        image(),
        gce(1, 10, 0, 0),
        image(1, 1, 2, 3, 0, <<>>, subblocks([<<1>>]))
      ])

    result = FormatParser.parse(file)
    m = result.intrinsics
    assert {result.width_px, result.height_px} == {100, 80}
    assert m.logical_screen.color_resolution_bits == 8
    assert m.logical_screen.global_color_table_sorted
    assert m.logical_screen.pixel_aspect_ratio == {64, 64}
    assert m.background_color == {0, 0, 255}
    assert m.global_color_table == [{255, 0, 0}, {0, 255, 0}, {0, 0, 255}, {255, 255, 255}]
    assert m.frame_count == 3 and m.graphic_count == 4 and m.animated
    assert m.duration_ms == 220
    assert m.loop_count == 0 and m.infinite_loop and m.has_transparency
    assert [%{loop_counts: [0], buffering_sizes: [256]}] = m.applications
    assert [%{data: "before frame", subblocks: ["before ", "frame"]}] = m.comments
    assert [first, second, third] = m.frames
    assert {first.left, first.top, first.width, first.height} == {2, 3, 20, 30}
    assert first.interlaced and first.local_color_table_sorted
    assert first.local_color_table == [{10, 20, 30}, {40, 50, 60}]
    assert first.active_color_count == 2
    assert first.graphic_control.disposal == :restore_background
    assert first.graphic_control.transparent_color_index == 1
    assert first.graphic_control.user_input and first.delay_ms == 70
    assert first.image_data_offset == first.offset + 17
    assert first.image_data.payload_bytes == 4 and first.image_data.subblock_count == 2

    assert [
             %{
               data: "Hello GIF",
               grid: %{left: 4, top: 5, cell_width: 8, cell_height: 9},
               graphic_control: %{disposal: :restore_previous},
               delay_ms: 50
             }
           ] = m.plain_text

    assert second.graphic_control == nil and second.delay_ms == 0 and
             second.active_color_count == 4

    assert third.graphic_control.disposal == :do_not_dispose and third.delay_ms == 100
    assert m.warnings == []
    assert Enum.map(m.blocks, & &1.offset) == Enum.sort(Enum.map(m.blocks, & &1.offset))
    assert List.last(m.blocks).offset == byte_size(file) - 1
  end

  test "ICC application data, spec-compliant XMP wire packets and arbitrary extensions" do
    icc = profile()
    <<a::binary-size(100), b::binary>> = icc
    magic = IO.iodata_to_binary([<<1>>, Enum.to_list(255..0//-1), <<0>>])
    packet = "<?xpacket begin='x'?><x:xmpmeta>hello</x:xmpmeta><?xpacket end='w'?>"
    longer = packet <> :binary.copy("a", 300)

    file =
      gif([
        application("ICCRGBG1012", subblocks([a, b])),
        application("XMP DataXMP", packet <> magic),
        application("XMP DataXMP", longer <> magic),
        application("ANIMEXTS1.0", subblocks([<<1, 3::little-16>>])),
        application("CUSTOM  123", subblocks([<<0, 255>>, "custom"])),
        <<0x21, 0xCE, subblocks(["name"])::binary>>,
        image()
      ])

    m = FormatParser.parse(file).intrinsics
    assert [%{data: ^icc, decoded: {:ok, %{color_space: "RGB "}}}] = m.icc_profiles
    assert [%{data: ^packet}, %{data: ^longer}] = m.xmp
    assert m.loop_count == 3 and not m.infinite_loop

    assert %{
             identifier: "CUSTOM  ",
             authentication_code: "123",
             subblocks: [<<0, 255>>, "custom"]
           } =
             List.last(m.applications)

    assert %{type: :unknown_extension, label: 0xCE, data: "name"} =
             Enum.find(m.blocks, &(&1.type == :unknown_extension))

    assert m.frame_count == 1 and m.scan_complete and m.warnings == []
  end

  test "files without palettes, controls or looping retain explicit unknown values" do
    data = <<"GIF87a", 10::little-16, 10::little-16, 0, 0, 0, image()::binary, 0x3B>>
    m = FormatParser.parse(data).intrinsics
    assert m.global_color_table == nil and m.global_color_count == 0
    assert m.logical_screen.pixel_aspect_ratio == nil
    assert m.background_color == nil and m.loop_count == nil
    assert not m.animated and not m.has_transparency
    assert [%{graphic_control: nil, active_color_count: 0}] = m.frames
  end

  test "truncation, invalid controls, unknown blocks and trailing bytes remain diagnostic" do
    file = gif([gce(0, 3, 0, 0), comment(["abc"]), image()])

    for size <- 6..(byte_size(file) - 1) do
      result = FormatParser.parse(binary_part(file, 0, size))
      assert result == {:error, "Unknown"} or not result.intrinsics.scan_complete
    end

    m = FormatParser.parse(file <> "trailer-data").intrinsics
    assert m.trailing_bytes == 12 and :trailing_data in m.warnings
    assert m.scan_complete

    m =
      gif([
        gce(2, 1, 1, 1),
        gce(7, 2, 1, 9),
        image(90, 70, 20, 20, 0, <<>>, subblocks([<<1>>])),
        gce(1, 3, 0, 0)
      ])
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert Enum.any?(m.warnings, &match?({:replaced_graphic_control, _}, &1))
    assert Enum.any?(m.warnings, &match?({:reserved_disposal_method, _}, &1))
    assert Enum.any?(m.warnings, &match?({:frame_outside_screen, _}, &1))
    assert Enum.any?(m.warnings, &match?({:invalid_transparency_index, _}, &1))
    assert :unused_graphic_control in m.warnings

    m =
      gif([<<0x21, 0xF9, 2, 1, 2, 0>>, image(), <<0x99>>])
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert m.frame_count == 1 and not m.scan_complete
    assert Enum.any?(m.warnings, &match?({:invalid_graphic_control, _}, &1))
    assert Enum.any?(m.warnings, &match?({{:unknown_block_marker, 0x99}, _}, &1))
  end

  test "invalid XMP trailer and ICC profile stay opaque instead of fabricating metadata" do
    m =
      gif([
        application("XMP DataXMP", subblocks(["bad"])),
        application("ICCRGBG1012", subblocks(["bad"])),
        image()
      ])
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert m.xmp == []
    assert [%{data: "bad", decoded: {:error, :invalid_icc_profile}}] = m.icc_profiles
    assert Enum.any?(m.warnings, &match?({:invalid_xmp_trailer, _}, &1))
    assert Enum.any?(m.warnings, &match?({:invalid_icc_profile, _}, &1))
    assert m.scan_complete and m.frame_count == 1
  end

  test "block, sub-block and metadata limits prevent unbounded work" do
    m =
      gif(List.duplicate(comment([]), 10_001)) |> FormatParser.parse() |> Map.fetch!(:intrinsics)

    assert length(m.blocks) == 10_000 and not m.scan_complete
    assert Enum.any?(m.warnings, &match?({:block_limit_reached, _}, &1))

    payload = :binary.copy(<<1, 0>>, 250_001) <> <<0>>

    m =
      gif([image(0, 0, 10, 10, 0, <<>>, payload)])
      |> FormatParser.parse()
      |> Map.fetch!(:intrinsics)

    assert :subblock_limit_reached in m.warnings
    assert [%{image_data: %{subblock_count: 250_000, complete: false}}] = m.frames
    refute m.scan_complete

    content = :binary.copy(<<255>>, 256)
    big = <<0x21, 0xFE, :binary.copy(content, 65_794)::binary, 0>>
    m = gif([big, image()]) |> FormatParser.parse() |> Map.fetch!(:intrinsics)
    assert [%{metadata_omitted: true}] = m.comments
    assert :metadata_limit_reached in m.warnings
    assert m.frame_count == 1 and m.scan_complete
  end
end
