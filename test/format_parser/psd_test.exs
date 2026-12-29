defmodule FormatParser.PSDTest do
  use ExUnit.Case, async: true
  alias FormatParser.Image
  alias FormatParser.Image.PSD

  test "real Photoshop document exposes all six layers and resource profiles" do
    image = FormatParser.parse(File.read!("priv/test.psd"))
    meta = image.intrinsics
    assert {image.format, image.width_px, image.height_px} == {:psd, 1023, 551}
    assert %{version: 1, channels: 3, depth: 8, color_mode: :rgb, layer_count: 6} = meta

    assert Enum.map(meta.layers, & &1.name) == [
             "Background",
             "X",
             "A",
             "M",
             "THE CREATIVITY CONFERENCE",
             "Layer"
           ]

    assert %{compression: :rle} = meta.composite_image
    # Verified against raw Adobe resource headers and their ICC, TIFF and IIM payloads.
    assert %{
             length: 3144,
             icc_metadata: {:ok, %{size: 3144, color_space: "RGB ", version: 0x02100000}}
           } =
             Enum.find(meta.resources, &(&1.id == 1039))

    assert %{length: 346, exif_metadata: {:ok, %{byte_order: :big, directories: directories}}} =
             Enum.find(meta.resources, &(&1.id == 1058))

    assert %{entries: ifd0} = Enum.find(directories, &(&1.kind == :ifd0))
    assert %{value: 1} = Enum.find(ifd0, &(&1.tag == 0x0112))
    assert %{length: 15_553, kind: :xmp} = Enum.find(meta.resources, &(&1.id == 1060))

    assert %{
             length: 23,
             iptc: %{
               datasets: [
                 %{record: 1, dataset: 90, data: <<27, 37, 71>>},
                 %{record: 1, dataset: 90, data: <<27, 37, 71>>},
                 %{record: 2, dataset: 0, data: <<0, 0>>}
               ]
             }
           } = Enum.find(meta.resources, &(&1.id == 1028))

    assert %{
             thumbnail: %{width_px: 160, height_px: 86, compressed_size: 4432, bits_per_pixel: 24}
           } =
             Enum.find(meta.resources, &(&1.id == 1036))
  end

  test "indexed palette, resolution and repeated unknown resources" do
    palette = :binary.copy(<<1>>, 256) <> :binary.copy(<<2>>, 256) <> :binary.copy(<<3>>, 256)
    resolution = <<300 * 65_536::32, 1::16, 1::16, 150 * 65_536::32, 1::16, 2::16>>

    resources =
      resource(1005, "", resolution) <>
        resource(9999, "abc", <<1, 2, 3>>) <> resource(9999, "q", <<4>>)

    image = document(1, 2, palette, resources, <<>>, <<0::16, 1>>) |> FormatParser.parse()
    assert Enum.at(image.intrinsics.color_mode_data.palette, 255) == {1, 2, 3}
    assert [res, first, second] = image.intrinsics.resources
    assert %{horizontal: 300.0, vertical: 150.0} = res.resolution
    assert {first.name, first.data, second.data} == {"abc", <<1, 2, 3>>, <<4>>}
    assert image.intrinsics.warnings == []
  end

  test "layer masks, unicode names, tags, negative layer count, and channel compression" do
    file = layered(1, false)
    image = FormatParser.parse(file)

    assert %{layer_count: 1, merged_transparency: true, global_mask: %{opacity: 100}} =
             image.intrinsics

    assert [layer] = image.intrinsics.layers

    assert %{
             name: "日",
             pascal_name: "A",
             width_px: 4,
             height_px: 3,
             opacity: 128,
             hidden: true,
             blend_mode: "mul ",
             mask: %{top: 0, disabled: true}
           } = layer

    assert [%{compression: :zip, id: -1, length: 3, offset: offset}] = layer.channels
    assert binary_part(file, offset, 3) == <<2::16, 42>>
    assert Enum.find(layer.additional_info, &(&1.key == "lyid")).layer_id == 7
    assert [%{key: "zzzz", data: <<5, 6, 7>>}] = image.intrinsics.document_tags
    assert image.intrinsics.warnings == []
  end

  test "PSB uses wide lengths and alternate layer info without retaining pixel payload" do
    image = FormatParser.parse(layered(2, true))
    assert image.format == :psb
    assert %{layer_count: 1, layer_info_source: "Lr16", layers: [%{name: "日"}]} = image.intrinsics
    assert [%{key: "Lr16", data: nil}, %{key: "zzzz"}] = image.intrinsics.document_tags
    assert image.intrinsics.warnings == []
  end

  test "truncated sections are bounded, malformed header is not classified" do
    assert PSD.parse("8BPS") == {:error, "8BPS"}
    assert {:error, _} = PSD.parse(<<"8BPS", 3::16, 0::160>>)
    file = layered(2, false)

    for size <- 0..(byte_size(file) - 1) do
      prefix = binary_part(file, 0, size)
      result = PSD.parse(prefix)
      assert match?(%Image{}, result) or match?({:error, ^prefix}, result)
    end

    assert %{warnings: [:truncated_color_mode_data]} =
             PSD.parse(header(1, 3) <> <<0xFFFFFFFF::32>>).intrinsics
  end

  test "huge lengths and layer counts are never traversed" do
    psb = header(2, 3) <> <<0::32, 0::32, 0xFFFFFFFFFFFFFFFF::64>>
    assert %{warnings: [:truncated_layer_mask_section]} = FormatParser.parse(psb).intrinsics
    mask = <<2::32, 32_767::signed-16, 0::32>>

    assert %{layer_count: 32_767, layers: [], warnings: [:layer_count_limit_reached]} =
             FormatParser.parse(document(1, 3, <<>>, <<>>, mask, <<0::16>>)).intrinsics

    resources = <<"8BIM", 1005::16, 0, 0, 0xFFFFFFFF::32>>

    assert %{warnings: [:truncated_resource]} =
             FormatParser.parse(document(1, 3, <<>>, resources, <<>>, <<0::16>>)).intrinsics
  end

  defp layered(version, alternate) do
    bits = if version == 2, do: 64, else: 32
    mask = <<0::signed-32, 0::signed-32, 3::signed-32, 4::signed-32, 255, 2, 0::16>>
    tags = tag("luni", <<1::32, 0x65E5::16>>, 32) <> tag("lyid", <<7::32>>, 32)
    extra = <<byte_size(mask)::32, mask::binary, 0::32, 1, "A", 0, 0, tags::binary>>

    record =
      <<0::signed-32, 0::signed-32, 3::signed-32, 4::signed-32, 1::16, -1::signed-16,
        3::size(bits), "8BIM", "mul ", 128, 1, 2, 0, byte_size(extra)::32, extra::binary>>

    info = <<-1::signed-16, record::binary, 2::16, 42>>
    info = info <> :binary.copy(<<0>>, rem(byte_size(info), 2))
    global = <<0::16, 0::64, 100::16, 128>>
    other = tag("zzzz", <<5, 6, 7>>, 32)

    layer_data =
      if alternate do
        <<0::size(bits), byte_size(global)::32, global::binary, tag("Lr16", info, bits)::binary,
          other::binary>>
      else
        <<byte_size(info)::size(bits), info::binary, byte_size(global)::32, global::binary,
          other::binary>>
      end

    document(version, 3, <<>>, <<>>, layer_data, <<1::16, 1, 2>>)
  end

  defp header(version, mode),
    do: <<"8BPS", version::16, 0::48, 3::16, 3::32, 4::32, 8::16, mode::16>>

  defp document(version, mode, color, resources, layers, image) do
    bits = if version == 2, do: 64, else: 32

    header(version, mode) <>
      <<byte_size(color)::32, color::binary, byte_size(resources)::32, resources::binary,
        byte_size(layers)::size(bits), layers::binary, image::binary>>
  end

  defp resource(id, name, data) do
    <<"8BIM", id::16, byte_size(name), name::binary>> <>
      :binary.copy(<<0>>, rem(byte_size(name) + 1, 2)) <>
      <<byte_size(data)::32, data::binary>> <> :binary.copy(<<0>>, rem(byte_size(data), 2))
  end

  defp tag(key, data, bits),
    do:
      <<"8BIM", key::binary-size(4), byte_size(data)::size(bits), data::binary>> <>
        :binary.copy(<<0>>, rem(byte_size(data), 2))
end
