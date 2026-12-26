defmodule FormatParser.EXRTest do
  use ExUnit.Case, async: true

  @magic <<0x76, 0x2F, 0x31, 0x01>>

  test "real scanline fixture exposes distinct display and data windows, RGB and custom metadata" do
    image = FormatParser.parse(File.read!("priv/test.exr"))
    assert %{format: :exr, width_px: 101, height_px: 101} = image
    assert %{version: 2, header_complete: true, part_count: 1, warnings: []} = image.intrinsics
    [part] = image.intrinsics.parts
    assert %{min: [0, 1], max: [99, 100], width: 100, height: 100} = part.data_window
    assert %{min: [0, 0], max: [100, 100]} = part.display_window
    assert part.compression == :zips
    assert part.fields["nuke/version"] == "9.0v5"

    assert Enum.map(part.channels, &{&1.name, &1.pixel_type}) == [
             {"B", :half},
             {"G", :half},
             {"R", :half}
           ]

    assert %{count: 100, invalid_offset_count: 0} = part.chunk_table
    assert part.missing_required == []
  end

  test "decodes typed attributes including unknown and application-specific names" do
    attrs = [
      attr("dataWindow", "box2i", box(-2, -3, 5, 6)),
      attr("cameraMake", "string", "Example Camera"),
      attr("exposure", "float", <<0.5::little-float-32>>),
      attr("double", "double", <<1.25::little-float-64>>),
      attr(
        "chromaticities",
        "chromaticities",
        floats([0.5, 0.25, 0.25, 0.5, 0.125, 0.25, 0.5, 0.5])
      ),
      attr("worldToCamera", "m44f", floats(Enum.to_list(1..16))),
      attr("matrix", "m33d", doubles(Enum.to_list(1..9))),
      attr("vector", "v2d", doubles([1, 2])),
      attr("vector3", "v3f", floats([1, 2, 3])),
      attr("vector3d", "v3d", doubles([1, 2, 3])),
      attr("v2i", "v2i", <<-1::little-signed-32, 2::little-signed-32>>),
      attr("v3i", "v3i", <<1::little-32, 2::little-32, 3::little-32>>),
      attr("floatbox", "box2f", floats([1, 2, 3, 4])),
      attr("floats", "floatvector", floats([0.5, 1.0])),
      attr("framesPerSecond", "rational", <<24_000::little-signed-32, 1001::little-32>>),
      attr("keyCode", "keycode", for(n <- 1..7, into: <<>>, do: <<n::little-32>>)),
      attr("timeCode", "timecode", <<0x12345647::little-32, 0x87654321::little-32>>),
      attr("multiView", "stringvector", sized("left") <> sized("right") <> sized("")),
      attr("envmap", "envmap", <<1>>),
      attr("lineOrder", "lineOrder", <<2>>),
      attr("deepImageState", "deepImageState", <<3>>),
      attr("preview", "preview", <<1::little-32, 1::little-32, 255, 0, 0, 255>>),
      attr("payload", "bytes", sized("application/json") <> "{}"),
      attr("idManifest", "idmanifest", <<100::little-64, 1, 2, 3>>),
      attr("custom", "unregistered", <<1, 2, 3>>)
    ]

    image = parse(attrs)
    [p] = image.intrinsics.parts
    f = p.fields
    assert {image.width_px, image.height_px} == {8, 10}
    assert f["cameraMake"] == "Example Camera"
    assert f["exposure"] == 0.5
    assert f["double"] == 1.25
    assert f["chromaticities"].red == [0.5, 0.25]
    assert f["worldToCamera"] == Enum.to_list(1..16)
    assert f["matrix"] == Enum.to_list(1..9)
    assert f["vector"] == [1.0, 2.0]
    assert f["vector3"] == [1.0, 2.0, 3.0]
    assert f["vector3d"] == [1.0, 2.0, 3.0]
    assert f["v2i"] == [-1, 2]
    assert f["v3i"] == [1, 2, 3]
    assert f["floatbox"] == %{min: [1.0, 2.0], max: [3.0, 4.0]}
    assert f["floats"] == [0.5, 1.0]
    assert %{numerator: 24_000, denominator: 1001} = f["framesPerSecond"]
    assert %{film_mfc_code: 1, perfs_per_count: 7} = f["keyCode"]

    assert %{
             hours: 12,
             minutes: 34,
             seconds: 56,
             frames: 7,
             drop_frame: true,
             binary_groups: [1, 2, 3, 4, 5, 6, 7, 8]
           } = f["timeCode"]

    assert f["multiView"] == ["left", "right", ""]
    assert f["envmap"] == :cube
    assert f["lineOrder"] == :random_y
    assert f["deepImageState"] == :tidy
    assert f["preview"] == %{width: 1, height: 1, byte_count: 4}
    assert f["payload"] == %{type_hint: "application/json", data: "{}"}

    assert %{uncompressed_size: 100, compressed_size: 3, compressed_data: <<1, 2, 3>>} =
             f["idManifest"]

    assert %{status: :opaque, value: <<1, 2, 3>>} = List.last(p.attributes)
  end

  test "multipart and deep headers are ordered and their offset tables are separate" do
    common = [
      attr("displayWindow", "box2i", box(0, 0, 3, 3)),
      attr("chunkCount", "int", <<1::little-32>>)
    ]

    channel_name = String.duplicate("A", 40)

    first =
      header(
        common ++ [attr("name", "string", "beauty"), attr("type", "string", "scanlineimage")]
      )

    second =
      header(
        common ++
          [
            attr("name", "string", "deep"),
            attr("type", "string", "deepscanline"),
            attr("channels", "chlist", channel(channel_name, 2, 1, 2, 3) <> <<0>>)
          ]
      )

    prefix = @magic <> <<0x1C02::little-32>> <> first <> second <> <<0>>
    start = byte_size(prefix) + 16
    image = FormatParser.parse(prefix <> <<start::little-64, start + 1::little-64, 0, 0>>)
    assert %{multipart: true, deep: true, long_names: true} = image.intrinsics.flags
    assert [a, b] = image.intrinsics.parts
    assert a.name == "beauty"
    assert b.type == "deepscanline"

    assert [
             %{
               name: ^channel_name,
               pixel_type: :float,
               p_linear: true,
               x_sampling: 2,
               y_sampling: 3
             }
           ] = b.channels

    assert a.chunk_table.offsets == [start]
    assert b.chunk_table.offsets == [start + 1]
    assert b.chunk_table.invalid_offset_count == 0
  end

  test "tiled mipmaps and ripmaps compute offset counts with the specified rounding" do
    # 5x3 with 2x2 tiles, rounding up: x levels 5,3,2,1; y levels 3,2,1.
    for {mode, count} <- [{0x10, 6}, {0x11, 10}, {0x12, 28}, {0x01, 8}] do
      attrs = [
        attr("dataWindow", "box2i", box(0, 0, 4, 2)),
        attr("tiles", "tiledesc", <<2::little-32, 2::little-32, mode>>)
      ]

      image = parse(attrs, 0x202, :binary.copy(<<0>>, count * 8))
      [p] = image.intrinsics.parts
      assert p.chunk_table.count == count
      assert p.chunk_table.invalid_offset_count == count
    end
  end

  test "malformed attributes do not hide later attributes; nonfinite numbers retain bits" do
    image =
      parse([
        attr("bad", "int", <<1>>),
        attr("badStrings", "stringvector", <<100::little-32, 1>>),
        attr("badChannels", "chlist", channel("R", 1, 0, 1, 1)),
        attr("badPreview", "preview", <<10::little-32, 10::little-32>>),
        attr("nan", "float", <<0x7FC00000::little-32>>),
        attr("infinity", "double", <<0x7FF0000000000000::little-64>>),
        attr("unknownCompression", "compression", <<255>>),
        attr("rate", "rational", <<1::little-32, 0::little-32>>),
        attr("displayWindow", "box2i", box(-10, -5, 10, 5))
      ])

    [p] = image.intrinsics.parts
    assert {image.width_px, image.height_px} == {21, 11}
    assert p.fields["nan"] == {:non_finite, 0x7FC00000}
    assert p.fields["infinity"] == {:non_finite, 0x7FF0000000000000}
    assert p.fields["unknownCompression"] == {:unknown, 255}
    assert p.fields["rate"].value == nil
    assert Enum.count(p.attributes, &(&1.status == :invalid)) == 4
    assert {:invalid_attribute, "badChannels"} in image.intrinsics.warnings
  end

  test "every truncated header prefix returns a recognized image without raising" do
    valid =
      @magic <>
        <<2::little-32>> <>
        header([
          attr("displayWindow", "box2i", box(0, 0, 15, 15)),
          attr("channels", "chlist", channel("R", 1, 0, 1, 1) <> <<0>>)
        ])

    for len <- 4..(byte_size(valid) - 1) do
      assert %{format: :exr} = FormatParser.parse(binary_part(valid, 0, len))
    end

    assert %{header_complete: false} =
             FormatParser.parse((valid <> <<>>) |> binary_part(0, byte_size(valid) - 1)).intrinsics
  end

  test "long names, negative lengths, invalid geometry and size limits fail safely" do
    name = String.duplicate("n", 32)
    image = parse([attr(name, "string", "x")])
    refute image.intrinsics.header_complete
    assert parse([attr(name, "string", "x")], 0x402).intrinsics.header_complete

    malformed = @magic <> <<2::little-32>> <> "bad\0int\0" <> <<-1::little-signed-32, 0>>
    refute FormatParser.parse(malformed).intrinsics.header_complete
    assert parse([attr("displayWindow", "box2i", box(2, 2, 1, 1))]).width_px == nil

    oversized = attr("large", "string", :binary.copy(<<1>>, 2 * 1024 * 1024 + 1))
    image = parse([oversized, attr("owner", "string", "test")])
    [p] = image.intrinsics.parts
    assert [%{status: :size_limit, value: nil}, %{value: "test"}] = p.attributes
    assert {:attribute_size_limit, "large"} in image.intrinsics.warnings
  end

  test "offset table is bounded and requires complete bytes" do
    attrs = [attr("chunkCount", "int", <<100_001::little-32>>)]
    assert :truncated_chunk_table in parse(attrs).intrinsics.warnings
    assert :chunk_table_limit in parse(attrs, 2, :binary.copy(<<0>>, 800_008)).intrinsics.warnings
  end

  defp parse(attrs, version \\ 2, tail \\ <<>>),
    do: FormatParser.parse(@magic <> <<version::little-32>> <> header(attrs) <> tail)

  defp header(attrs), do: IO.iodata_to_binary([attrs, <<0>>])
  defp attr(name, type, value), do: name <> <<0>> <> type <> <<0>> <> sized(value)
  defp sized(value), do: <<byte_size(value)::little-32, value::binary>>

  defp box(x, y, r, b),
    do: <<x::little-signed-32, y::little-signed-32, r::little-signed-32, b::little-signed-32>>

  defp channel(name, type, linear, x, y),
    do:
      name <>
        <<0, type::little-signed-32, linear, 0, 0, 0, x::little-signed-32, y::little-signed-32>>

  defp floats(values), do: for(n <- values, into: <<>>, do: <<n::little-float-32>>)
  defp doubles(values), do: for(n <- values, into: <<>>, do: <<n::little-float-64>>)
end
