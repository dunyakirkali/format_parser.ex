defmodule FormatParser.XCFTest do
  use ExUnit.Case, async: true

  test "real GIMP file contains four ordered layer headers and image metadata" do
    image = FormatParser.parse(File.read!("priv/test.xcf"))
    assert %{format: :xcf, width_px: 640, height_px: 400} = image
    i = image.intrinsics

    assert %{
             version: 0,
             pointer_bits: 32,
             color_mode: :rgb,
             compression: :rle,
             layer_count: 4,
             warnings: []
           } = i

    assert i.precision == %{
             code: 150,
             bits_per_channel: 8,
             encoding: :gamma,
             sample_type: :integer
           }

    assert i.resolution == %{x_ppi: 72.0, y_ppi: 72.0}
    assert i.metadata.comment == "Created with GIMP"
    assert Enum.map(i.layers, & &1.name) == ["shadow", "shine", "shape", "Background"]
    assert Enum.map(i.layers, & &1.hierarchy.bytes_per_pixel) == [4, 4, 4, 3]
    assert hd(i.layers).values.active_layer
    assert hd(i.layers).hierarchy.level.expected_tile_count == 70
    assert hd(i.layers).hierarchy.level.complete
    assert hd(i.layers).hierarchy.level.invalid_offset_count == 0
  end

  test "modern 64-bit directories, layer mask, channel, effect, path and tile hierarchy" do
    props = [
      prop(17, <<2>>),
      prop(18, <<-20::signed-32, 1, 200::signed-32, 2>>),
      prop(19, <<300.0::float-32, 150.0::float-32>>),
      prop(40, <<0::32, 0xFFFFFFFF::32, str("Set")::binary>>)
    ]

    header = image_header(26, 650, props)
    # Calculate exact absolute locations, using equally sized dummy pointers.
    layer = fn h, mask, effect ->
      <<64::32, 32::32, 1::32, str("Layer")::binary,
        properties([
          prop(2, <<>>),
          prop(29, <<>>),
          prop(30, <<1::32, 2::32>>),
          prop(15, <<-10::signed-32, 20::signed-32>>),
          prop(33, <<0.5::float-32>>),
          prop(7, <<30::32>>),
          prop(34, <<6::32>>),
          prop(41, <<0::32>>)
        ])::binary, h::64, mask::64, effect::64, 0::64>>
    end

    channel = fn name, h, fx ->
      <<64::32, 32::32, str(name)::binary,
        properties([
          prop(3, <<>>),
          prop(16, <<1, 2, 3>>),
          prop(38, <<0.5::float-32, 0.25::float-32, 1.0::float-32>>)
        ])::binary, h::64, fx::64, 0::64>>
    end

    fx = fn mask ->
      IO.iodata_to_binary([
        str("Blur"),
        str("icon"),
        str("gegl:gaussian-blur"),
        str("1.0"),
        properties([
          prop(44, <<1::32>>),
          prop(45, str("std-dev-x") <> <<3::32, 2.5::float-32>>),
          prop(45, str("enabled") <> <<2::32, 1::32>>)
        ]),
        <<mask::64>>
      ])
    end

    path =
      str("Curve") <>
        sized(
          properties([prop(43, <<>>), prop(34, <<2::32>>)]) <>
            <<1::32, 1::32, 1::32, 1::32, 2::32, 1::32, 0::32, 3.5::float-32, 4.5::float-32>>
        )

    start = byte_size(header) + 6 * 8
    mask_offset = start + byte_size(layer.(0, 0, 0))
    channel_offset = mask_offset + byte_size(channel.("Mask", 0, 0))
    effect_offset = channel_offset + byte_size(channel.("Selection", 0, 0))
    path_offset = effect_offset + byte_size(fx.(0))
    hierarchy_offset = path_offset + byte_size(path)
    level_offset = hierarchy_offset + 28
    tile_offset = level_offset + 24

    file =
      header <>
        <<start::64, 0::64, channel_offset::64, 0::64, path_offset::64, 0::64>> <>
        layer.(hierarchy_offset, mask_offset, effect_offset) <>
        channel.("Mask", 0, 0) <>
        channel.("Selection", 0, 0) <>
        fx.(0) <>
        path <>
        <<64::32, 32::32, 16::32, level_offset::64, 0::64, 64::32, 32::32, tile_offset::64, 0::64,
          17>>

    i = FormatParser.parse(file).intrinsics

    assert %{
             version: 26,
             pointer_bits: 64,
             layer_count: 1,
             channel_count: 1,
             path_count: 1,
             warnings: []
           } = i

    assert i.precision.bits_per_channel == 32
    assert i.precision.sample_type == :float

    assert i.values.guides == [
             %{coordinate: -20, orientation: :horizontal},
             %{coordinate: 200, orientation: :vertical}
           ]

    assert i.values.item_set.label == "Set"
    assert [l] = i.layers
    assert %{name: "Layer", color_mode: :rgba, width: 64, height: 32} = l
    assert %{x: -10, y: 20} = l.values.offsets
    assert l.values.float_opacity == 0.5
    assert l.values.mode.mode == :multiply
    assert l.values.group_item
    assert l.values.item_path == [1, 2]
    assert l.values.color_tag == :red
    assert l.mask.name == "Mask"
    assert l.mask.values.float_color == [0.5, 0.25, 1.0]

    assert %{
             bytes_per_pixel: 16,
             level: %{expected_tile_count: 1, tile_offsets: [^tile_offset], complete: true}
           } = l.hierarchy

    assert [effect] = l.effects
    assert effect.operation == "gegl:gaussian-blur"
    assert effect.operation_version == "1.0"

    assert Enum.map(Enum.filter(effect.properties, &(&1.id == 45)), & &1.value.value) == [
             2.5,
             true
           ]

    assert [%{name: "Selection"}] = i.channels

    assert [
             %{
               name: "Curve",
               values: %{selected_path: true, color_tag: :green},
               strokes: [stroke]
             }
           ] = i.paths

    assert stroke.closed
    assert stroke.points == [%{type: 0, coordinates: [3.5, 4.5]}]
  end

  test "image properties retain palette, parasites, sample points and unknown data" do
    exif = <<"II", 42::little-16, 8::little-32, 0::little-16, 0::little-32>>

    props = [
      # Historical colormap length is the number of colors plus four, not RGB bytes.
      <<1::32, 6::32, 2::32, 255, 0, 0, 0, 255, 0>>,
      prop(
        21,
        parasite("gimp-comment", "Hello\0") <>
          parasite("gimp-metadata", "<xmp/>") <>
          parasite("exif-data", exif) <> parasite("custom", <<1, 2>>)
      ),
      prop(22, <<2::32>>),
      prop(
        24,
        <<25.4::float-32, 2::32>> <>
          str("mm") <> str("mm") <> str("mm") <> str("millimeter") <> str("millimeters")
      ),
      prop(27, <<12::32, 13::32>>),
      prop(39, <<12::32, 13::32, 7::32, 0::32, 0::32>>),
      prop(99, <<1, 2, 3>>)
    ]

    i = FormatParser.parse(image_header(1, nil, props) <> <<0::32, 0::32>>).intrinsics
    assert i.values.colormap == [[255, 0, 0], [0, 255, 0]]
    assert {:corrected_property_length, 1} in i.warnings
    assert i.values.unit == :millimeters
    assert i.values.user_unit.names.singular == "millimeter"
    assert i.values.sample_points == [%{x: 12, y: 13, pick_mode: :cmyk, padding: [0, 0]}]
    assert i.values.old_sample_points == [%{x: 12, y: 13}]
    assert i.metadata.comment == "Hello"
    assert i.metadata.xmp == "<xmp/>"
    assert i.metadata.exif_data == exif

    assert %{
             byte_order: :little,
             container: :classic,
             directories: [%{kind: :ifd0, offset: 8, entries: []}],
             warnings: []
           } = i.metadata.exif

    assert List.last(i.parasites).data == <<1, 2>>
    assert %{name: {:unknown, 99}, status: :opaque, value: <<1, 2, 3>>} = List.last(i.properties)
  end

  test "legacy vector and original path properties expose control points" do
    vectors =
      <<1::32, 0::32, 1::32>> <>
        str("Vector") <>
        <<12::32, 1::32, 0::32, 1::32, 1::32>> <>
        parasite("meta", "text") <>
        <<1::32, 0::32, 3::32, 1::32, 1::32, 1.0::float-32, 2.0::float-32, 0.5::float-32>>

    old =
      <<0::32, 1::32>> <>
        str("Old") <>
        <<0::32, 2, 0::32, 1::32, 1::32, 0::32, -5::signed-32, 7::signed-32>>

    i =
      FormatParser.parse(
        image_header(2, nil, [prop(23, old), prop(25, vectors)]) <> <<0::32, 0::32>>
      ).intrinsics

    assert i.path_count == 1

    assert [%{name: "Vector", strokes: [%{points: [%{coordinates: [1.0, 2.0, 0.5]}]}]}] =
             i.legacy_paths

    assert [%{name: "Old", points: [%{coordinates: [-5, 7]}]}] = i.values.paths.paths
    assert hd(i.legacy_paths).parasites == [%{data: "text", name: "meta", size: 4, flags: 1}]
  end

  test "linked paths, vector styles, transforms, nonfinite floats and custom units" do
    link = <<1::32>> <> str("../unopened.svg") <> <<50::32, 60::32>>
    color = str("RGBA u8") <> sized(<<1, 2, 3, 4>>) <> sized(<<>>)
    fill = <<0::32, 1::32>> <> color <> str("Pattern") <> str("Collection") <> <<0::32>>

    style =
      <<0::32, 42::32, 1::32, 1::32>> <>
        fill <>
        fill <>
        <<1.5::float-32, 1::32, 2::32, 4.0::float-32, 1::32, 2.0::float-32>>

    props = [
      <<48::32, byte_size(link) - 4::32, link::binary>>,
      prop(
        49,
        <<-1::signed-32, 2::signed-32, 1::32>> <> for(n <- 1..9, into: <<>>, do: <<n::float-32>>)
      ),
      prop(47, style),
      prop(33, <<0x7FC00000::32>>),
      prop(24, <<1.0::float-32, 2::32>> <> str("inch") <> str("in") <> str("in"))
    ]

    i = FormatParser.parse(image_header(25, 175, props) <> <<0::64, 0::64, 0::64>>).intrinsics
    assert i.precision.encoding == :perceptual
    assert i.values.link_layer.path == "../unopened.svg"
    assert {:corrected_property_length, 48} in i.warnings
    assert i.values.transform.matrix == Enum.to_list(1..9)
    assert i.values.vector_layer.options.fill.color.samples == <<1, 2, 3, 4>>
    assert i.values.vector_layer.options.stroke.dashes == [2.0]
    assert i.values.float_opacity == {:non_finite, 0x7FC00000}
    assert i.values.user_unit.names == %{identifier: "inch", symbol: "in", abbreviation: "in"}
  end

  test "truncation, repeated and out-of-range offsets do not raise" do
    header = image_header(11, 150, [prop(17, <<1>>)])
    start = byte_size(header) + 5 * 8

    file =
      header <>
        <<start::64, start::64, 0xFFFFFFFFFFFFFFFF::64, 0::64, 0::64, 1::32, 1::32, 1::32,
          str("Layer")::binary, 0::32, 0::32, 0::64, start::64>>

    assert [a, b, c] = FormatParser.parse(file).intrinsics.layers
    assert a.mask.status == :repeated_offset
    assert b.status == :repeated_offset
    assert c.status == :invalid_offset

    for len <- 9..(byte_size(file) - 1) do
      assert %{format: :xcf} = FormatParser.parse(binary_part(file, 0, len))
    end
  end

  test "oversized properties are skipped and subsequent known properties remain visible" do
    large = :binary.copy(<<0>>, 2 * 1024 * 1024 + 1)

    i =
      FormatParser.parse(
        image_header(1, nil, [prop(99, large), prop(17, <<1>>)]) <> <<0::32, 0::32>>
      ).intrinsics

    assert [%{status: :size_limit}, %{status: :decoded}] = i.properties
    assert i.compression == :rle
    assert {:property_size_limit, 99} in i.warnings
  end

  defp image_header(version, precision, props) do
    tag =
      if version == 0,
        do: "file",
        else: "v" <> String.pad_leading(Integer.to_string(version), 3, "0")

    <<"gimp xcf ", tag::binary, 0, 64::32, 32::32, 0::32>> <>
      if(version >= 4, do: <<precision::32>>, else: <<>>) <> properties(props)
  end

  defp str(value), do: sized(value <> <<0>>)
  defp sized(value), do: <<byte_size(value)::32, value::binary>>
  defp prop(id, data), do: <<id::32, byte_size(data)::32, data::binary>>
  defp properties(props), do: IO.iodata_to_binary([props, <<0::32, 0::32>>])
  defp parasite(name, data), do: str(name) <> <<1::32>> <> sized(data)
end
