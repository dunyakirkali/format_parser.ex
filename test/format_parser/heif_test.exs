defmodule FormatParser.HEIFTest do
  use ExUnit.Case, async: true

  defp box(type, data), do: <<byte_size(data) + 8::32, type::binary-size(4), data::binary>>
  defp full(type, version, flags, data), do: box(type, <<version, flags::24, data::binary>>)

  defp ftyp(major, compatible \\ "mif1"),
    do: box("ftyp", <<major::binary-size(4), 0::32, compatible::binary>>)

  defp property(w, h), do: full("ispe", 0, 0, <<w::32, h::32>>)

  defp infe(id, type, extra \\ <<>>) do
    full("infe", 3, 0, <<id::32, 0::16, type::binary-size(4), 0, extra::binary>>)
  end

  defp location(id, method, ref, base, extents) do
    bytes =
      Enum.map_join(extents, fn {index, offset, length} ->
        <<index::32, offset::32, length::32>>
      end)

    <<id::32, method::16, ref::16, base::32, length(extents)::16, bytes::binary>>
  end

  defp tiff do
    <<"II", 42::little-16, 8::little-32, 1::little-16, 0x0100::little-16, 4::little-16,
      1::little-32, 640::little-32, 0::little-32>>
  end

  defp synthetic do
    primary = 70_000
    exif = <<0::32, tiff()::binary>>
    first = "<xmp>"
    second = "</xmp>"
    data = "XX" <> exif <> first <> "ZZ" <> second

    items = [
      infe(1, "hvc1"),
      infe(primary, "av01"),
      infe(primary + 1, "Exif"),
      infe(primary + 2, "mime", <<"application/rdf+xml", 0, 0>>),
      infe(primary + 3, "uri ", <<"opaque:reference", 0>>)
    ]

    metadata = full("iinf", 1, 0, <<length(items)::32, IO.iodata_to_binary(items)::binary>>)

    locations =
      location(primary + 1, 1, 0, 2, [{0, 0, byte_size(exif)}]) <>
        location(primary + 2, 1, 0, 2 + byte_size(exif), [{0, 0, 5}, {1, 7, 6}]) <>
        location(primary + 3, 0, 1, 0, [{0, 0, 1}])

    iloc = full("iloc", 2, 0, <<4::4, 4::4, 4::4, 4::4, 3::32, locations::binary>>)

    icc =
      <<132::32, 0::32, 0x04300000::32, "mntr", "RGB ", "XYZ ", 2026::16, 12::16, 26::16, 12::16,
        0::16, 0::16, "acsp", 0::size(92 * 8)>>

    props =
      property(16, 16) <>
        property(640, 480) <>
        full("pixi", 0, 0, <<3, 10, 10, 10>>) <>
        box("colr", <<"nclx", 9::16, 16::16, 9::16, 128>>) <>
        box("irot", <<1>>) <>
        box("imir", <<1>>) <>
        box("clap", <<640::32, 1::32, 480::32, 1::32, -1::signed-32, 2::32, 0::32, 1::32>>) <>
        box("pasp", <<2::32, 1::32>>) <>
        box("colr", <<"prof", icc::binary>>) <>
        full("auxC", 0, 0, <<"urn:example:aux", 0, 1, 2>>) <>
        box("zzzz", <<5, 6, 7>>) <> box("clli", <<1000::16, 400::16>>)

    assoc = Enum.map_join(2..12, &<<1::1, &1::15>>)
    ipma = full("ipma", 1, 1, <<2::32, 1::32, 1, 0x8001::16, primary::32, 11, assoc::binary>>)
    iprp = box("iprp", box("ipco", props) <> ipma)

    refs =
      full(
        "iref",
        1,
        0,
        box("thmb", <<1::32, 1::16, primary::32>>) <>
          box("cdsc", <<primary + 1::32, 1::16, primary::32>>)
      )

    meta =
      full(
        "meta",
        0,
        0,
        full("pitm", 1, 0, <<primary::32>>) <>
          metadata <>
          iloc <>
          iprp <> refs <> box("idat", data)
      )

    ftyp("avif") <> meta
  end

  test "real HEIC chooses the primary grid, not the first tile, and extracts associated metadata" do
    image = FormatParser.parse(File.read!("priv/test.heic"))
    assert {image.format, image.width_px, image.height_px} == {:heic, 5712, 4284}
    meta = image.intrinsics
    assert meta.dimension_source == :primary_ispe
    assert meta.primary_item_id == 46
    assert length(meta.items) == 123
    assert meta.primary_item.info.item_type == "grid"
    assert meta.primary_item.metadata.width_px == 5712

    assert Enum.any?(
             meta.primary_item.properties,
             &match?(%{type: "colr", value: %{icc_metadata: {:ok, _}}}, &1)
           )

    assert Enum.any?(meta.item_references, &(&1.type == "auxl"))

    assert Enum.any?(
             meta.metadata_items,
             &match?(%{item_type: "Exif", value: %{exif: {:ok, _}}}, &1)
           )

    assert Enum.any?(meta.metadata_items, &match?(%{item_type: "mime", value: %{xmp: _}}, &1))
    assert Enum.any?(meta.entity_groups, &(&1.type == "altr"))
    assert meta.warnings == []
  end

  test "original FFmpeg AVIF fixture is independently verified as 96 by 64 pixels" do
    image = FormatParser.parse(File.read!("priv/test-generated.avif"))
    assert {image.format, image.width_px, image.height_px} == {:avif, 96, 64}
    props = image.intrinsics.primary_item.properties
    assert Enum.any?(props, &match?(%{type: "pixi", value: %{bits_per_channel: [8, 8, 8]}}, &1))

    assert Enum.any?(
             props,
             &match?(
               %{
                 type: "av1C",
                 value: %{profile: 0, chroma_subsampling_x: 1, chroma_subsampling_y: 1}
               },
               &1
             )
           )

    assert image.intrinsics.warnings == []
  end

  test "original two-frame AVIF sequence retains both primary image and track timing" do
    image = FormatParser.parse(File.read!("priv/test-sequence.avif"))
    assert {image.format, image.width_px, image.height_px} == {:avif, 96, 64}
    assert image.intrinsics.major_brand == "avis"
    [track] = image.intrinsics.tracks
    assert track.handler == "pict"
    assert track.sample_table.sample_count.count == 2
    assert track.sample_table.timing.sample_count == 2
    assert track.media_header.duration_seconds == {16_384, 16_384}
    assert image.intrinsics.warnings == []
  end

  test "minimal existing detection fixtures do not invent dimensions" do
    for {path, format} <- [{"priv/test.heif", :heif}, {"priv/test.avif", :avif}] do
      image = FormatParser.parse(File.read!(path))
      assert image.format == format
      assert is_nil(image.width_px)
      assert is_nil(image.height_px)
    end
  end

  test "32-bit item IDs, large property associations, multiple extents and ICC/Exif/XMP" do
    image = FormatParser.parse(synthetic())
    assert {image.width_px, image.height_px} == {640, 480}
    meta = image.intrinsics
    assert meta.primary_item_id == 70_000
    assert length(meta.items) == 5
    assert meta.primary_item.info.item_type == "av01"
    assert Enum.map(meta.primary_item.properties, & &1.index) == Enum.to_list(2..12)
    props = Map.new(meta.primary_item.properties, &{&1.type, &1})
    assert props["irot"].value.rotation_degrees_ccw == 90
    assert props["imir"].value.axis == 1
    assert props["clap"].value.horizontal_offset == {-1, 2}
    assert props["pasp"].value.horizontal_spacing == 2
    assert props["auxC"].value.auxiliary_type == "urn:example:aux"
    assert props["zzzz"].raw == <<5, 6, 7>>
    assert props["clli"].value.max_content_light_level == 1000
    assert props["colr"].value.icc_metadata |> elem(0) == :ok
    [exif, xmp] = meta.metadata_items
    assert exif.value.tiff_offset == 4
    assert {:ok, _} = exif.value.exif
    assert xmp.value.xmp == "<xmp></xmp>"
    assert {:external_item_reference, 70_003} in meta.warnings
    assert Enum.any?(meta.item_references, &(&1.type == "cdsc" and &1.to_item_ids == [70_000]))
  end

  test "extended box length, compatible brands and size-to-end boxes" do
    payload = <<"mif1", 0::32, "avif">>
    file = <<1::32, "ftyp", 16 + byte_size(payload)::64, payload::binary, 0::32, "free", 1, 2, 3>>
    image = FormatParser.parse(file)
    assert image.format == :avif
    [ftyp, free] = image.intrinsics.boxes
    assert ftyp.header_size == 16
    assert free.size == 11
    refute Map.has_key?(ftyp, :data)
  end

  test "ordinary MP4 brands are not classified as HEIF" do
    assert %FormatParser.Video{format: :mp4} = FormatParser.parse(ftyp("mp42", "isom"))
  end

  test "primary grid can give dimensions without association and method zero uses absolute offsets" do
    grid = <<0, 0, 1, 2, 300::16, 200::16>>
    f = ftyp("mif1")
    mdat = box("mdat", grid)

    loc =
      full(
        "iloc",
        0,
        0,
        <<4::4, 4::4, 0::4, 0::4, 1::16, 3::16, 0::16, 1::16, byte_size(f) + 8::32,
          byte_size(grid)::32>>
      )

    info = full("iinf", 0, 0, <<1::16, infe(3, "grid")::binary>>)
    meta = full("meta", 0, 0, full("pitm", 0, 0, <<3::16>>) <> loc <> info)
    image = FormatParser.parse(f <> mdat <> meta)
    assert {image.width_px, image.height_px} == {300, 200}
    assert image.intrinsics.dimension_source == :primary_grid
    assert image.intrinsics.primary_item.metadata.rows == 2
    assert image.intrinsics.primary_item.metadata.columns == 3
  end

  test "malformed and truncated files cannot read outside enclosing boxes or extents" do
    file = synthetic()

    for size <- 20..(byte_size(file) - 1) do
      assert %FormatParser.Image{format: :avif} = FormatParser.parse(binary_part(file, 0, size))
    end

    large = ftyp("avif") <> <<0xFFFFFFFF::32, "meta", 0::32>>
    assert {:invalid_box_size, 20} in FormatParser.parse(large).intrinsics.warnings

    invalid_loc = full("iloc", 2, 0, <<4::4, 4::4, 4::4, 4::4, 0xFFFFFFFF::32>>)
    image = FormatParser.parse(ftyp("avif") <> full("meta", 0, 0, invalid_loc))
    assert :invalid_or_excessive_location in image.intrinsics.warnings
  end

  test "unknown oversized properties retain indexes without copying payloads" do
    huge = box("zzzz", :binary.copy(<<0>>, 65_537))
    meta = full("meta", 0, 0, box("iprp", box("ipco", huge)))
    image = FormatParser.parse(ftyp("mif1") <> meta)
    [prop] = image.intrinsics.item_properties
    assert prop.index == 1
    assert prop.warning == :property_metadata_limit
    refute Map.has_key?(prop, :raw)
  end

  test "image sequence headers supply dimensions and timing when no primary item exists" do
    tkhd =
      full(
        "tkhd",
        0,
        3,
        <<1::32, 2::32, 7::32, 0::32, 200::32, 0::64, 0::16, 0::16, 0::16, 0::16, 0::size(36 * 8),
          320 * 65_536::32, 240 * 65_536::32>>
      )

    mdhd = full("mdhd", 0, 0, <<1::32, 2::32, 1000::32, 200::32, 0::1, 5::5, 14::5, 7::5, 0::16>>)
    hdlr = full("hdlr", 0, 0, <<0::32, "pict", 0::96, 0>>)
    stts = full("stts", 0, 0, <<1::32, 4::32, 50::32>>)
    stsz = full("stsz", 0, 0, <<10::32, 4::32>>)

    sample =
      box(
        "av01",
        <<0::48, 1::16, 0::128, 320::16, 240::16, 72 * 65_536::32, 72 * 65_536::32, 0::32, 1::16,
          0::256, 24::16, 0xFFFF::16, box("av1C", <<0x81, 0, 0x0C, 0>>)::binary>>
      )

    stsd = full("stsd", 0, 0, <<1::32, sample::binary>>)

    track =
      box(
        "trak",
        tkhd <> box("mdia", mdhd <> hdlr <> box("minf", box("stbl", stts <> stsz <> stsd)))
      )

    movie = box("moov", track)
    image = FormatParser.parse(ftyp("avis") <> movie)
    assert {image.format, image.width_px, image.height_px} == {:avif, 320, 240}
    assert image.intrinsics.dimension_source == :track_header
    [track] = image.intrinsics.tracks
    assert track.header.track_id == 7
    assert track.media_header.duration_seconds == {200, 1000}
    assert track.media_header.language == "eng"
    assert track.sample_table.timing.sample_count == 4
    assert track.sample_table.timing.duration == 200
    assert track.sample_table.sample_count.count == 4
    [desc] = track.sample_table.descriptions
    assert desc.width_px == 320
    assert hd(desc.properties).type == "av1C"
  end
end
