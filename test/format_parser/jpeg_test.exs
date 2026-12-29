defmodule FormatParser.JPEGTest do
  use ExUnit.Case, async: true

  defp segment(code, data), do: <<0xFF, code, byte_size(data) + 2::16, data::binary>>
  defp jpeg(parts), do: IO.iodata_to_binary([<<0xFF, 0xD8>>, parts, <<0xFF, 0xD9>>])

  defp frame(code \\ 0xC0, height \\ 2),
    do: segment(code, <<8, height::16, 3::16, 1, 1, 0x11, 0>>)

  defp scan, do: segment(0xDA, <<1, 1, 0, 0, 63, 0>>)

  defp exif,
    do:
      <<"II", 42::little-16, 8::little-32, 1::little-16, 0x0112::little-16, 3::little-16,
        1::little-32, 6::little-16, 0::16, 0::little-32>>

  defp profile do
    <<148::32, "test", 0x04300000::32, "mntr", "RGB ", "XYZ ", 2026::16, 1::16, 2::16, 3::16,
      4::16, 5::16, "acsp", "APPL", 0::32, "TEST", "MODL", 0::64, 1::32, 63_190::signed-32,
      65_536::signed-32, 54_061::signed-32, "test", 0::128, 0::224, 1::32, "desc", 144::32, 4::32,
      "text">>
  end

  test "real progressive JPEG with all scans, dimensions, and JFIF" do
    result = FormatParser.parse(File.read!("priv/test.jpg"))
    assert result.width_px == 313 and result.height_px == 234
    m = result.intrinsics
    assert hd(m.frames).encoding == :progressive_dct
    assert length(m.scans) > 1
    assert hd(m.jfif).x_density == 72
    assert m.entropy_bytes > 0
    assert m.warnings == []
  end

  test "marker scanner skips stuffed bytes and restart markers and reads metadata after scans" do
    data =
      jpeg([
        frame(),
        scan(),
        <<1, 2, 0xFF, 0, 3, 0xFF, 0xD0, 4, 0xFF, 0xFF>>,
        segment(0xFE, "between scans"),
        scan(),
        <<5, 6>>
      ])

    result = FormatParser.parse(data)
    assert %FormatParser.Image{format: :jpg, width_px: 3, height_px: 2} = result
    assert result.intrinsics.comments == ["between scans"]
    assert length(result.intrinsics.scans) == 2
    assert result.intrinsics.restart_markers == %{0 => 1}
    assert result.intrinsics.entropy_bytes == 10
    assert result.intrinsics.warnings == []
    assert Enum.map(result.intrinsics.segments, & &1.name) == [:soi, :sof, :sos, :com, :sos, :eoi]
  end

  test "JPEG encoding tables, scan parameters, DNL and hierarchical markers" do
    values = :binary.copy(<<7>>, 64)
    values16 = :binary.copy(<<256::16>>, 64)
    huffman = <<0x01, 1, 0::120, 10>>

    data =
      jpeg([
        frame(0xC2, 0),
        segment(0xDB, <<0, values::binary, 0x11, values16::binary>>),
        segment(0xC4, huffman),
        segment(0xCC, <<0x10, 3>>),
        segment(0xDD, <<8::16>>),
        segment(0xDC, <<9::16>>),
        segment(0xDE, <<8, 9::16, 3::16, 1, 1, 0x11, 0>>),
        segment(0xDF, <<0x11>>),
        scan(),
        <<1>>
      ])

    result = FormatParser.parse(data)
    m = result.intrinsics
    assert result.height_px == 9
    assert hd(hd(m.quantization_tables)).values == List.duplicate(7, 64)
    assert Enum.at(hd(m.quantization_tables), 1).precision_bits == 16
    assert Enum.at(hd(m.quantization_tables), 1).values == List.duplicate(256, 64)
    assert hd(hd(m.huffman_tables)).symbols == [10]
    assert hd(hd(m.arithmetic_tables)).conditioning == 3
    assert m.restart_intervals == [8]
    assert hd(m.hierarchical_frames).height_px == 9
    assert hd(m.expansions).vertical == 1
    assert hd(m.scans).spectral_end == 63
  end

  test "JFIF thumbnail, JFXX variants, Adobe and SPIFF metadata" do
    palette = :binary.copy(<<0, 1, 2>>, 256)

    data =
      jpeg([
        segment(0xE0, <<"JFIF", 0, 1, 2, 1, 96::16, 96::16, 1, 1, 1, 2, 3>>),
        segment(0xE0, <<"JFXX", 0, 0x10, 0xFF, 0xD8, 0xFF, 0xD9>>),
        segment(0xE0, <<"JFXX", 0, 0x11, 1, 1, palette::binary, 0>>),
        segment(0xE0, <<"JFXX", 0, 0x13, 1, 1, 4, 5, 6>>),
        segment(0xEE, <<"Adobe", 100::16, 1::16, 2::16, 1>>),
        segment(0xE8, <<"SPIFF", 0, 2, 0, 0, 3, 2::32, 3::32, 1, 8, 5, 1, 72::32, 72::32>>),
        frame()
      ])

    m = FormatParser.parse(data).intrinsics
    assert hd(m.jfif).thumbnail_rgb == <<1, 2, 3>>
    assert Enum.map(m.jfxx, & &1.encoding) == [:jpeg, :indexed, :rgb]
    assert Enum.at(m.jfxx, 1).palette_rgb == palette
    assert hd(m.adobe).color_transform == 1
    assert hd(m.spiff).vertical_resolution == 72
  end

  test "Exif and XMP, multi-segment ICC and extended XMP assembled in order" do
    icc = profile()
    <<a::binary-size(70), b::binary>> = icc
    guid = String.duplicate("A", 32)

    data =
      jpeg([
        frame(),
        segment(0xE1, <<"Exif", 0, 0, exif()::binary>>),
        segment(0xE1, <<"http://ns.adobe.com/xap/1.0/", 0, "<xmp/>">>),
        segment(
          0xE1,
          <<"http://ns.adobe.com/xmp/extension/", 0, guid::binary, 6::32, 3::32, "def">>
        ),
        segment(
          0xE1,
          <<"http://ns.adobe.com/xmp/extension/", 0, guid::binary, 6::32, 0::32, "abc">>
        ),
        segment(0xE2, <<"ICC_PROFILE", 0, 2, 2, b::binary>>),
        segment(0xE2, <<"ICC_PROFILE", 0, 1, 2, a::binary>>),
        segment(0xE2, <<"MPF", 0, exif()::binary>>)
      ])

    m = FormatParser.parse(data).intrinsics
    assert {:ok, exif} = hd(m.exif).decoded
    assert hd(hd(exif.directories).entries).value == 6
    assert m.xmp == ["<xmp/>"]
    assert m.extended_xmp == [%{guid: guid, data: "abcdef"}]
    assert m.icc_profile.data == icc
    assert {:ok, icc_metadata} = m.icc_profile.decoded
    assert icc_metadata.color_space == "RGB "
    assert icc_metadata.tags == [%{signature: "desc", offset: 144, length: 4, in_bounds: true}]
    assert {:ok, _} = hd(m.mpf).decoded
  end

  test "split Photoshop resource blocks and IPTC IIM datasets" do
    iptc = <<0x1C, 2, 25, 4::16, "test", 0x1C, 2, 25, 0x8001::16, 3, "one">>

    resource =
      <<"8BIM", 0x0404::16, 0, 0, byte_size(iptc)::32, iptc::binary,
        0::size(rem(byte_size(iptc), 2) * 8)>>

    <<a::binary-size(7), b::binary>> = resource

    m =
      FormatParser.parse(
        jpeg([
          frame(),
          segment(0xED, <<"Photoshop 3.0", 0, a::binary>>),
          segment(0xED, <<"Photoshop 3.0", 0, b::binary>>),
          segment(0xEB, <<"opaque", 0, 1>>)
        ])
      ).intrinsics

    assert m.photoshop.warnings == []
    assert Enum.map(hd(m.photoshop.resources).iptc.datasets, & &1.data) == ["test", "one"]
    assert Enum.all?(hd(m.photoshop.resources).iptc.datasets, &(&1.name == :keywords))
    assert m.opaque_segments == [%{marker: 0xEB, data: <<"opaque", 0, 1>>}]
  end

  test "JUMBF packet envelopes retain opaque content and order" do
    m =
      FormatParser.parse(
        jpeg([
          frame(),
          segment(0xEB, <<"JP", 3::16, 1::32, "box">>),
          segment(0xEB, <<"JP", 3::16, 2::32, "next">>)
        ])
      ).intrinsics

    assert m.jumbf_packets == [
             %{instance: 3, sequence: 1, data: "box"},
             %{instance: 3, sequence: 2, data: "next"}
           ]
  end

  test "large runs of marker fill and stuffed bytes avoid scanning pixels as markers" do
    fill = :binary.copy(<<0xFF>>, 100_000)

    assert FormatParser.parse(jpeg([fill, frame(), scan(), fill, <<0, 7>>, segment(0xFE, "end")])).intrinsics.comments ==
             ["end"]
  end

  test "incomplete ICC and overlapping extended XMP chunks are not misrepresented" do
    guid = String.duplicate("B", 32)

    m =
      FormatParser.parse(
        jpeg([
          frame(),
          segment(0xE2, <<"ICC_PROFILE", 0, 2, 2, "part">>),
          segment(
            0xE1,
            <<"http://ns.adobe.com/xmp/extension/", 0, guid::binary, 6::32, 0::32, "abcd">>
          ),
          segment(
            0xE1,
            <<"http://ns.adobe.com/xmp/extension/", 0, guid::binary, 6::32, 3::32, "def">>
          )
        ])
      ).intrinsics

    assert m.icc_profile.error == :incomplete_or_inconsistent_chunks
    assert hd(m.extended_xmp).error == :incomplete_or_inconsistent_chunks
  end

  test "malformed lengths, truncated segments and every prefix are safe" do
    good =
      jpeg([frame(), segment(0xE1, <<"Exif", 0, 0, exif()::binary>>), scan(), <<1, 0xFF, 0, 2>>])

    for n <- 3..byte_size(good),
        do:
          assert(%FormatParser.Image{format: :jpg} = FormatParser.parse(binary_part(good, 0, n)))

    m = FormatParser.parse(<<0xFF, 0xD8, 0xFF, 0xE1, 0, 1>>).intrinsics
    assert :missing_eoi in m.warnings
    assert :missing_frame in m.warnings

    for code <- 0xC0..0xFE, code not in 0xD0..0xD9, length <- 0..24 do
      assert %FormatParser.Image{format: :jpg} =
               FormatParser.parse(jpeg([frame(), segment(code, :binary.copy(<<255>>, length))]))
    end
  end

  test "PNG reuses Exif decoder while preserving original payload" do
    chunk = fn type, data ->
      <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>
    end

    bytes =
      IO.iodata_to_binary([
        <<137, 80, 78, 71, 13, 10, 26, 10>>,
        chunk.("IHDR", <<1::32, 1::32, 8, 2, 0, 0, 0>>),
        chunk.("eXIf", exif()),
        chunk.("iCCP", <<"Example", 0, 0, :zlib.compress(profile())::binary>>),
        chunk.("IDAT", :zlib.compress(<<0, 0, 0, 0>>)),
        chunk.("IEND", <<>>)
      ])

    m = FormatParser.parse(bytes).intrinsics
    assert m.exif == exif()
    assert {:ok, _} = m.exif_metadata
    assert {:ok, profile} = m.icc_metadata
    assert profile.color_space == "RGB "
  end
end
