defmodule FormatParser.JBIG2Test do
  use ExUnit.Case, async: true

  @magic <<0x97, "JB2", 0x0D, 0x0A, 0x1A, 0x0A>>

  defp segment(number, type, page, body) do
    {flags, association} =
      if page > 255, do: {type + 64, <<page::32>>}, else: {type, <<page>>}

    {<<number::32, flags, 0, association::binary, byte_size(body)::32>>, body}
  end

  defp file(segments, type, count \\ 1) do
    flag = if type == :sequential, do: 1, else: 0

    header =
      if is_nil(count), do: <<@magic, flag + 2>>, else: <<@magic, flag, count::32>>

    body =
      case type do
        :sequential -> Enum.map(segments, fn {header, data} -> [header, data] end)
        :random_access -> [Enum.map(segments, &elem(&1, 0)), Enum.map(segments, &elem(&1, 1))]
      end

    IO.iodata_to_binary([header, body])
  end

  defp page(width, height, ppm \\ 0, flags \\ 1, stripes \\ 0),
    do: <<width::32, height::32, ppm::32, ppm::32, flags, stripes::16>>

  test "existing random-access fixture contains page information and comments" do
    image = FormatParser.parse(File.read!("priv/test.jb2"))
    assert {image.format, image.width_px, image.height_px} == {:jb2, 800, 1200}
    assert image.intrinsics.organization == :random_access
    assert image.intrinsics.declared_page_count == 1
    assert image.intrinsics.segment_count == 6
    [first, page_segment | _] = image.intrinsics.segments
    assert first.data_offset == 80
    assert first.extension.encoding == :latin1
    assert Enum.any?(first.extension.comments, &(&1.name == "Version" and &1.value == "1.0.0"))
    assert page_segment.data_offset == 184
    [info] = image.intrinsics.pages
    assert info.x_resolution_px_per_metre == nil
    assert info.end_of_page
    assert image.intrinsics.end_of_file
    assert image.intrinsics.complete
    assert {:invalid_end_of_file, 5} in image.intrinsics.warnings
  end

  test "sequential multipage files use page one and parse all page flags" do
    segments = [
      segment(1, 52, 0, <<2::32, 1::32, 7::32>>),
      segment(2, 48, 1, page(100, 200, 11_811, 0xFF)),
      segment(3, 49, 1, <<>>),
      segment(4, 48, 2, page(640, 480)),
      segment(5, 49, 2, <<>>),
      segment(6, 51, 0, <<>>)
    ]

    image = FormatParser.parse(file(segments, :sequential, 2))
    assert {image.width_px, image.height_px} == {100, 200}
    assert image.intrinsics.page_count == 2
    assert image.intrinsics.complete
    [first, second] = image.intrinsics.pages
    assert first.x_resolution_px_per_metre == 11_811
    assert first.eventually_lossless and first.may_contain_refinements
    assert first.default_pixel_value == 1
    assert first.default_combination_operator == :xnor
    assert first.requires_auxiliary_buffers and first.combination_operator_overridden
    assert first.may_contain_colour
    assert second.width_px == 640
    assert hd(image.intrinsics.segments).profile_ids == [1, 7]
  end

  test "random-access with unknown page count and 32-bit page association" do
    segments = [
      segment(1, 48, 1, page(5, 6)),
      segment(2, 49, 1, <<>>),
      segment(3, 48, 256, page(7, 8)),
      segment(4, 49, 256, <<>>),
      segment(5, 51, 0, <<>>)
    ]

    image = FormatParser.parse(file(segments, :random_access, nil))
    assert image.intrinsics.page_count_unknown
    assert is_nil(image.intrinsics.declared_page_count)
    assert Enum.map(image.intrinsics.pages, & &1.page) == [1, 256]
    assert Enum.at(image.intrinsics.segments, 2).page_association_size == 4
    assert image.intrinsics.segments |> hd() |> Map.fetch!(:data_offset) == 70
    assert {image.width_px, image.height_px} == {5, 6}
  end

  test "unknown striped height is resolved only by a finished valid page" do
    start = [
      segment(1, 48, 1, page(20, 0xFFFFFFFF, 0, 1, 0x8000 + 100)),
      segment(2, 50, 1, <<99::32>>),
      segment(3, 50, 1, <<149::32>>)
    ]

    image = FormatParser.parse(file(start, :sequential))
    assert is_nil(image.height_px)
    assert image.width_px == 20

    image = FormatParser.parse(file(start ++ [segment(4, 49, 1, <<>>)], :sequential))
    assert image.height_px == 150
    assert hd(image.intrinsics.pages).stripe_end_rows == [99, 149]

    invalid = Enum.take(start, 2) ++ [segment(3, 50, 1, <<50::32>>), segment(4, 49, 1, <<>>)]
    image = FormatParser.parse(file(invalid, :sequential))
    assert is_nil(image.height_px)
    assert {:invalid_stripe, 1} in image.intrinsics.warnings

    region = <<20::32, 1::32, 0::32, 150::32, 0, 1>>

    image =
      FormatParser.parse(
        file(start ++ [segment(4, 38, 1, region), segment(5, 49, 1, <<>>)], :sequential)
      )

    assert is_nil(image.height_px)
    assert {:unresolved_page_height, 1} in image.intrinsics.warnings
  end

  test "extension names and values retain order and encoding" do
    latin = <<0x20000000::32, "name", 0, "caf", 0xE9, 0, "name", 0, 0, 0>>
    wide = <<0x20000002::32, ?n::16, 0::16, 0x0130::16, 0::16, 0::16>>
    segments = [segment(1, 62, 0, latin), segment(2, 62, 0, wide), segment(3, 51, 0, <<>>)]
    [a, b, _] = FormatParser.parse(file(segments, :sequential, 0)).intrinsics.segments

    assert a.extension.comments == [
             %{name: "name", value: <<?c, ?a, ?f, 0xE9>>},
             %{name: "name", value: ""}
           ]

    assert b.extension.encoding == :ucs2_be
    assert b.extension.comments == [%{name: <<?n::16>>, value: <<0x0130::16>>}]
  end

  test "long reference count and variable reference number widths" do
    header = <<257::32, 62, 7::3, 5::29, 0x3F, 1::16, 2::16, 3::16, 4::16, 256::16, 0, 4::32>>
    wide = <<65_537::32, 62, 1::3, 3::5, 65_536::32, 0, 4::32>>
    segments = [{header, <<0x1234::32>>}, {wide, <<0x1234::32>>}, segment(65_538, 51, 0, <<>>)]
    [first, second, _] = FormatParser.parse(file(segments, :sequential, 0)).intrinsics.segments
    assert first.referred_to_segments == [1, 2, 3, 4, 256]
    assert first.retention_flags == <<0x3F>>
    assert second.referred_to_segments == [65_536]
  end

  test "segment bounds, unknown length and reference limits never scan guessed offsets" do
    {header, _} = segment(2, 38, 1, <<1, 2, 3>>)

    image =
      FormatParser.parse(file([segment(1, 48, 1, page(4, 5)), {header, <<1>>}], :sequential))

    assert {image.width_px, image.height_px} == {4, 5}
    assert not image.intrinsics.complete
    assert {:truncated_segment_body, 2} in image.intrinsics.warnings

    unknown = <<2::32, 38, 0, 1, 0xFFFFFFFF::32>>

    image =
      FormatParser.parse(file([segment(1, 48, 1, page(4, 5)), {unknown, <<0, 1>>}], :sequential))

    assert {:unknown_segment_length, 2} in image.intrinsics.warnings
    assert not image.intrinsics.complete

    huge = <<1::32, 62, 7::3, 100_000::29>>
    image = FormatParser.parse(file([{huge, <<>>}], :sequential))
    assert {:reference_limit, 13} in image.intrinsics.warnings
    assert image.intrinsics.segments == []
  end

  test "every truncated prefix is safe including random-access headers" do
    full =
      file(
        [segment(1, 48, 1, page(20, 30)), segment(2, 49, 1, <<>>), segment(3, 51, 0, <<>>)],
        :random_access
      )

    for size <- 8..(byte_size(full) - 1) do
      assert %FormatParser.Image{format: :jb2} = FormatParser.parse(binary_part(full, 0, size))
    end
  end

  test "invalid fields and trailing data are diagnosed" do
    raw =
      file(
        [segment(1, 48, 1, page(20, 30)), segment(2, 49, 1, <<>>), segment(3, 51, 0, <<>>)],
        :sequential,
        2
      )

    image = FormatParser.parse(raw <> <<1, 2, 3>>)
    assert image.intrinsics.trailing_bytes == 3
    assert :trailing_data in image.intrinsics.warnings
    assert {:page_count_mismatch, 2, 1} in image.intrinsics.warnings

    raw = file([{<<1::32, 62, 5::3, 0::5>>, <<>>}], :sequential)
    assert {:invalid_reference_count, 13} in FormatParser.parse(raw).intrinsics.warnings
  end

  test "region and colour-palette header metadata do not decode pixels" do
    region = <<20::32, 30::32, 2::32, 3::32, 12, 0>>
    palette = <<2, 3, 1, 10::32>>

    segments = [
      segment(1, 48, 1, page(40, 50, 0, 0x80)),
      segment(2, 54, 1, palette),
      segment(3, 38, 1, region),
      segment(4, 49, 1, <<>>),
      segment(5, 51, 0, <<>>)
    ]

    [_, pal, reg, _, _] = FormatParser.parse(file(segments, :sequential)).intrinsics.segments
    assert pal.colour_palette.colour_space == 1
    assert pal.colour_palette.component_count == 3
    assert pal.colour_palette.value_count == 10
    assert reg.region.width_px == 20
    assert reg.region.x_offset == 2
    assert reg.region.combination_operator == :replace
    assert reg.region.colour_extension
  end

  test "metadata and segment limits bound copying and inventory" do
    data = <<0x10000000::32>> <> :binary.copy(<<0>>, 65_537)
    image = FormatParser.parse(file([segment(1, 62, 0, data)], :sequential))
    assert {:extension_metadata_limit, 1} in image.intrinsics.warnings
    refute Map.has_key?(hd(image.intrinsics.segments).extension, :data)

    segments = Enum.map(1..10_001, &segment(&1, 15, 0, <<>>))
    image = FormatParser.parse(file(segments, :sequential, nil))
    assert image.intrinsics.segment_count == 10_000
    assert not image.intrinsics.complete
    assert {:segment_limit, 110_009} in image.intrinsics.warnings
  end
end
