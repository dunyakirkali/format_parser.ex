defmodule FormatParser.TIFFTest do
  use ExUnit.Case, async: true

  defp uint(value, size, :little), do: <<value::little-unsigned-size(size * 8)>>
  defp uint(value, size, :big), do: <<value::unsigned-size(size * 8)>>
  defp ints(values, size, endian), do: Enum.map_join(values, &uint(&1, size, endian))
  defp doubles(values, :little), do: Enum.map_join(values, &<<&1::little-float-64>>)
  defp doubles(values, :big), do: Enum.map_join(values, &<<&1::float-64>>)

  # Synthetic directory graph builder: place IFDs first, then external values.
  # Each entry declares TIFF tag, type, count and exact bytes or a directory pointer.
  defp tiff(dirs, endian, layout) do
    {header_size, word, count_size, marker} =
      if layout == :bigtiff, do: {16, 8, 8, 43}, else: {8, 4, 2, 42}

    {offsets, data_start} =
      Enum.map_reduce(dirs, header_size, fn {entries, _}, offset ->
        size = count_size + length(entries) * (4 + 2 * word) + word
        {offset, offset + size + padding(size, layout)}
      end)

    {blocks, {_, payloads}} =
      Enum.map_reduce(dirs, {data_start, []}, fn {entries, next}, acc ->
        {records, acc} =
          Enum.map_reduce(entries, acc, &encode_entry(&1, &2, offsets, word, endian, layout))

        next_offset = if is_nil(next), do: 0, else: Enum.fetch!(offsets, next)

        size = count_size + length(entries) * (4 + 2 * word) + word

        {[
           uint(length(entries), count_size, endian),
           records,
           uint(next_offset, word, endian),
           :binary.copy(<<0>>, padding(size, layout))
         ], acc}
      end)

    order = if endian == :little, do: "II", else: "MM"
    extra = if layout == :bigtiff, do: uint(8, 2, endian) <> <<0, 0>>, else: <<>>

    IO.iodata_to_binary([
      order,
      uint(marker, 2, endian),
      extra,
      uint(header_size, word, endian),
      blocks,
      Enum.reverse(payloads)
    ])
  end

  defp encode_entry({tag, type, count, value}, {at, payloads}, offsets, word, endian, layout) do
    value =
      case value do
        {:pointer, index} -> uint(Enum.fetch!(offsets, index), word, endian)
        data -> data
      end

    prefix = uint(tag, 2, endian) <> uint(type, 2, endian) <> uint(count, word, endian)

    if byte_size(value) <= word do
      {prefix <> value <> :binary.copy(<<0>>, word - byte_size(value)), {at, payloads}}
    else
      pad = padding(byte_size(value), layout)

      {prefix <> uint(at, word, endian),
       {at + byte_size(value) + pad, [[value, :binary.copy(<<0>>, pad)] | payloads]}}
    end
  end

  defp padding(size, :classic), do: rem(2 - rem(size, 2), 2)
  defp padding(size, :bigtiff), do: rem(8 - rem(size, 8), 8)

  defp fields(directory), do: Map.new(directory.entries, &{&1.tag, &1})
  defp directory(result, kind), do: Enum.find(result.intrinsics.directories, &(&1.kind == kind))

  test "classic TIFF metadata, main pages and nested IFDs in both byte orders" do
    for endian <- [:little, :big] do
      root = [
        {256, 3, 1, uint(720, 2, endian)},
        {257, 4, 1, uint(480, 4, endian)},
        {258, 3, 3, ints([8, 8, 8], 2, endian)},
        {259, 3, 1, uint(5, 2, endian)},
        {271, 2, 6, <<"Canon", 0>>},
        {274, 3, 1, uint(6, 2, endian)},
        {282, 5, 1, ints([300, 1], 4, endian)},
        {322, 4, 1, uint(128, 4, endian)},
        {323, 4, 1, uint(128, 4, endian)},
        {324, 4, 2, ints([10_000, 20_000], 4, endian)},
        {325, 4, 2, ints([200, 300], 4, endian)},
        {330, 13, 1, {:pointer, 2}},
        {34_665, 4, 1, {:pointer, 3}},
        {34_853, 4, 1, {:pointer, 4}},
        {65_000, 7, 5, <<7, 6, 5, 4, 3>>}
      ]

      dirs = [
        {root, 1},
        {[{256, 3, 1, uint(80, 2, endian)}, {257, 3, 1, uint(60, 2, endian)}], nil},
        {[{256, 3, 1, uint(10, 2, endian)}], nil},
        {[{0x829A, 5, 1, ints([1, 125], 4, endian)}], nil},
        {[{1, 2, 2, <<"N", 0>>}, {2, 5, 3, ints([52, 1, 9, 1, 0, 1], 4, endian)}], nil}
      ]

      result = FormatParser.parse(tiff(dirs, endian, :classic))
      assert {result.format, result.width_px, result.height_px} == {:tif, 720, 480}
      assert result.intrinsics.container == :classic
      assert result.intrinsics.byte_order == endian
      assert result.intrinsics.page_count == 2
      assert result.intrinsics.warnings == []
      # TIFF 6.0: 8-byte header + 2-byte count + 15 12-byte entries + 4-byte next IFD.
      assert result.intrinsics.page_offsets == [8, 194]
      assert directory(result, :ifd1).offset == 194
      tags = fields(directory(result, :ifd0))
      assert tags[258].value == [8, 8, 8]
      assert tags[271].raw_data == <<"Canon", 0>>
      assert tags[282].value == {300, 1}
      assert tags[324].name == :tile_offsets
      assert tags[324].value == [10_000, 20_000]
      assert tags[65_000].value == <<7, 6, 5, 4, 3>>
      assert fields(directory(result, :ifd1))[256].value == 80
      assert fields(directory(result, :sub_ifd))[256].value == 10
      assert fields(directory(result, :exif))[0x829A].value == {1, 125}
      assert fields(directory(result, :gps))[2].value == [{52, 1}, {9, 1}, {0, 1}]
    end
  end

  test "BigTIFF handles long8, slong8, ifd8 and eight-byte inline and external values" do
    for endian <- [:little, :big] do
      entries = [
        {256, 16, 1, uint(4_294_967_300, 8, endian)},
        {257, 16, 1, uint(50, 8, endian)},
        {271, 2, 6, <<"Nikon", 0>>},
        {273, 16, 2, ints([4_294_967_400, 4_294_967_500], 8, endian)},
        {330, 18, 1, {:pointer, 1}},
        {65_001, 17, 1, uint(0xFFFFFFFFFFFFFFFE, 8, endian)},
        {65_002, 5, 1, ints([72, 1], 4, endian)}
      ]

      result = FormatParser.parse(tiff([{entries, nil}, {[], nil}], endian, :bigtiff))
      assert {result.format, result.width_px, result.height_px} == {:tif, 4_294_967_300, 50}
      assert result.intrinsics.container == :bigtiff
      assert result.intrinsics.page_count == 1
      assert result.intrinsics.warnings == []
      tags = fields(directory(result, :ifd0))
      assert tags[273].value == [4_294_967_400, 4_294_967_500]
      assert tags[65_001].value == -2
      assert tags[65_002].value == {72, 1}
      # BigTIFF: 16-byte header, 8-byte count, seven 20-byte entries,
      # 8-byte next IFD and 4 bytes of alignment padding.
      assert tags[330].value == 176
      assert directory(result, :sub_ifd).offset == 176
    end
  end

  test "embedded TIFF ICC, XMP, Photoshop and word-padded IPTC metadata" do
    xmp = "<x:xmpmeta>hello</x:xmpmeta>"
    iptc = <<0x1C, 2, 25, 0, 2, "ab", 0>>
    photoshop = <<"8BIM", 0x0404::16, 0, 0, 7::32, 0x1C, 2, 25, 0, 2, "ab", 0>>

    icc =
      <<132::32, 0::32, 0x04300000::32, "mntr", "RGB ", "XYZ ", 2026::16, 12::16, 26::16, 12::16,
        0::16, 0::16, "acsp", 0::92*8>>

    for endian <- [:little, :big] do
      words =
        if endian == :little,
          do: for(<<word::32 <- iptc>>, into: <<>>, do: <<word::little-32>>),
          else: iptc

      entries = [
        {256, 3, 1, uint(32, 2, endian)},
        {257, 3, 1, uint(32, 2, endian)},
        {700, 1, byte_size(xmp), xmp},
        {33_723, 4, 2, words},
        {34_377, 1, byte_size(photoshop), photoshop},
        {34_675, 7, byte_size(icc), icc}
      ]

      result = FormatParser.parse(tiff([{entries, nil}], endian, :classic))
      profiles = Map.new(directory(result, :ifd0).profiles, &{&1.type, &1})
      assert profiles.xmp.data == xmp
      assert {:ok, %{color_space: "RGB "}} = profiles.icc.decoded
      assert [%{data: "ab", name: :keywords}] = profiles.iptc.decoded.datasets
      assert profiles.iptc.decoded.warnings == []

      assert [%{id: 0x0404, iptc: %{datasets: [%{data: "ab"}]}}] =
               profiles.photoshop.decoded.resources
    end
  end

  test "GeoTIFF keys resolve inline, SHORT, DOUBLE and ASCII parameters and invalid references" do
    for endian <- [:little, :big] do
      keys = [
        1,
        1,
        1,
        5,
        1024,
        0,
        1,
        2,
        2048,
        0,
        1,
        4326,
        2057,
        34_736,
        1,
        0,
        2049,
        34_737,
        5,
        0,
        65_000,
        34_735,
        2,
        24,
        5,
        6
      ]

      entries = [
        {34_735, 3, length(keys), ints(keys, 2, endian)},
        {34_736, 12, 1, doubles([6_378_137.0], endian)},
        {34_737, 2, 6, <<"WGS8|", 0>>}
      ]

      result = FormatParser.parse(tiff([{entries, nil}], endian, :classic))

      assert [%{type: :geotiff, decoded: {:ok, %{revision: {1, 1}, keys: parsed}}}] =
               directory(result, :ifd0).profiles

      assert Enum.map(parsed, & &1.value) == [2, 4326, 6_378_137.0, "WGS8|", [5, 6]]

      invalid = [{34_735, 3, 8, ints([1, 1, 1, 1, 2049, 34_737, 10, 0], 2, endian)}]
      result = FormatParser.parse(tiff([{invalid, nil}], endian, :classic))

      assert [%{type: :geotiff, decoded: {:ok, %{keys: [%{error: :invalid_parameter_range}]}}}] =
               directory(result, :ifd0).profiles
    end
  end

  test "invalid offsets, malformed BigTIFF headers, cyclic directories and truncations are safe" do
    file = <<"MM", 43::16, 8::16, 0::16, 16::64, 1::64, 256::16, 16::16, 1::64, 30::64, 16::64>>
    result = FormatParser.parse(file)
    assert result.intrinsics.page_count == 1
    assert {:repeated_ifd_offset, 16} in result.intrinsics.warnings
    assert FormatParser.parse(<<"MM", 43::16, 4::16, 0::16, 16::64>>) == {:error, "Unknown"}

    result =
      FormatParser.parse(
        <<"II", 43::little-16, 8::little-16, 0::16, 0xFFFFFFFFFFFFFFFF::little-64>>
      )

    assert {:invalid_ifd, 0xFFFFFFFFFFFFFFFF} in result.intrinsics.warnings
    assert result.intrinsics.page_count == 0

    for size <- 4..byte_size(file) do
      assert is_map(FormatParser.parse(binary_part(file, 0, size))) or
               FormatParser.parse(binary_part(file, 0, size)) == {:error, "Unknown"}
    end
  end

  test "duplicate tags preserve order and oversized byte arrays remain available as binaries" do
    blob = :binary.copy(<<42>>, 65_537)

    entries = [
      {256, 3, 1, <<10::16>>},
      {65_000, 1, byte_size(blob), blob},
      {65_001, 4, 1, <<1::32>>},
      {65_001, 4, 1, <<2::32>>}
    ]

    result = FormatParser.parse(tiff([{entries, nil}], :big, :classic))
    fields = directory(result, :ifd0).entries
    assert Enum.map(fields, & &1.tag) == [256, 65_000, 65_001, 65_001]
    assert Enum.at(fields, 1).value == blob
    assert Enum.map(Enum.take(fields, -2), & &1.value) == [1, 2]
    assert result.intrinsics.warnings == []
  end

  test "large BigTIFF directory counts and invalid typed value offsets are bounded" do
    huge =
      <<"II", 43::little-16, 8::little-16, 0::16, 16::little-64, 0xFFFFFFFFFFFFFFFF::little-64>>

    result = FormatParser.parse(huge)
    assert {:entry_limit_reached, 16} in result.intrinsics.warnings

    invalid =
      <<"MM", 43::16, 8::16, 0::16, 16::64, 1::64, 65_000::16, 16::16, 2::64,
        0xFFFFFFFFFFFFFFFF::64, 0::64>>

    result = FormatParser.parse(invalid)
    assert {:invalid_value_offset, 65_000} in result.intrinsics.warnings

    assert fields(directory(result, :ifd0))[65_000].raw_value_or_offset ==
             <<0xFFFFFFFFFFFFFFFF::64>>
  end

  test "real TIFF fixtures expose named metadata" do
    # Independently identified with file(1): CCITT Group 4 (4) and LZW (5).
    for {path, compression, width, height} <- [
          {"priv/test.tif", 4, 1728, 2376},
          {"priv/test2.tif", 5, 320, 240}
        ] do
      result = path |> File.read!() |> FormatParser.parse()
      assert result.intrinsics.page_count >= 1
      assert result.intrinsics.warnings == []
      tags = fields(directory(result, :ifd0))
      assert tags[259].name == :compression
      assert tags[259].value == compression
      assert {result.width_px, result.height_px} == {width, height}
    end
  end
end
