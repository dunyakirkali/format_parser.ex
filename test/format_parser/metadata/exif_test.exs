defmodule FormatParser.Metadata.ExifTest do
  use ExUnit.Case, async: true
  alias FormatParser.Metadata.Exif

  defp le_entry(tag, type, count, value),
    do: <<tag::little-16, type::little-16, count::little-32, value::binary-size(4)>>

  defp be_entry(tag, type, count, value),
    do: <<tag::16, type::16, count::32, value::binary-size(4)>>

  test "little-endian directories, exact rational values, GPS, and unknown tags" do
    # IFD0 starts at 8, contains four fields; Exif at 62, GPS at 92, values at 146.
    tiff =
      IO.iodata_to_binary([
        <<"II", 42::little-16, 8::little-32, 4::little-16>>,
        le_entry(0x010F, 2, 6, <<146::little-32>>),
        le_entry(0x0112, 3, 1, <<6::little-16, 0::16>>),
        le_entry(0x8769, 4, 1, <<62::little-32>>),
        le_entry(0x8825, 4, 1, <<92::little-32>>),
        <<0::little-32, 2::little-16>>,
        le_entry(0x829A, 5, 1, <<152::little-32>>),
        le_entry(0xA434, 2, 5, <<160::little-32>>),
        <<0::little-32, 4::little-16>>,
        le_entry(1, 2, 2, <<"N", 0, 0, 0>>),
        le_entry(2, 5, 3, <<165::little-32>>),
        le_entry(3, 2, 2, <<"E", 0, 0, 0>>),
        le_entry(4, 5, 3, <<189::little-32>>),
        <<0::little-32>>,
        <<"Canon", 0, 1::little-32, 125::little-32, "Lens", 0, 52::little-32, 1::little-32,
          9::little-32, 1::little-32, 0::little-32, 1::little-32, 4::little-32, 1::little-32,
          30::little-32, 1::little-32, 1::little-32, 2::little-32>>
      ])

    assert {:ok, result} = Exif.parse(tiff)
    assert result.byte_order == :little
    assert result.warnings == []

    dirs =
      Map.new(result.directories, fn d -> {d.kind, Map.new(d.entries, &{&1.name, &1.value})} end)

    assert dirs.ifd0.make == "Canon"
    assert dirs.ifd0.orientation == 6
    assert dirs.exif.exposure_time == {1, 125}
    assert dirs.exif.lens_model == "Lens"
    assert dirs.gps.gps_latitude == [{52, 1}, {9, 1}, {0, 1}]
    assert dirs.gps.gps_longitude == [{4, 1}, {30, 1}, {1, 2}]
  end

  test "big-endian all classic TIFF field types and unknown tag numbers" do
    fields = [
      be_entry(65_000, 1, 2, <<1, 2, 0, 0>>),
      be_entry(65_001, 2, 4, <<"abc", 0>>),
      be_entry(65_002, 3, 2, <<256::16, 512::16>>),
      be_entry(65_003, 4, 1, <<100_000::32>>),
      be_entry(65_004, 5, 1, <<170::32>>),
      be_entry(65_005, 6, 1, <<-3::signed-8, 0::24>>),
      be_entry(65_006, 7, 4, <<1, 2, 3, 4>>),
      be_entry(65_007, 8, 2, <<-4::signed-16, 7::signed-16>>),
      be_entry(65_008, 9, 1, <<-60::signed-32>>),
      be_entry(65_009, 10, 1, <<178::32>>),
      be_entry(65_010, 11, 1, <<1.5::float-32>>),
      be_entry(65_011, 12, 1, <<186::32>>),
      be_entry(65_012, 13, 1, <<194::32>>)
    ]

    tiff =
      IO.iodata_to_binary([
        <<"MM", 42::16, 8::32, length(fields)::16>>,
        fields,
        <<0::32>>,
        <<1::32, 3::32, -1::signed-32, 2::signed-32, 3.25::float-64, 0::16, 0::32>>
      ])

    assert {:ok, result} = Exif.parse(tiff)
    assert result.warnings == []

    assert Enum.map(hd(result.directories).entries, & &1.value) ==
             [
               [1, 2],
               "abc",
               [256, 512],
               100_000,
               {1, 3},
               -3,
               <<1, 2, 3, 4>>,
               [-4, 7],
               -60,
               {-1, 2},
               1.5,
               3.25,
               194
             ]

    assert Enum.all?(hd(result.directories).entries, &is_nil(&1.name))
  end

  test "IFD1 thumbnail extraction and directory cycles" do
    tiff =
      IO.iodata_to_binary([
        <<"MM", 42::16, 8::32, 0::16, 14::32, 2::16>>,
        be_entry(0x0201, 4, 1, <<44::32>>),
        be_entry(0x0202, 4, 1, <<4::32>>),
        <<8::32, 0xFF, 0xD8, 0xFF, 0xD9>>
      ])

    assert {:ok, result} = Exif.parse(tiff)
    assert result.thumbnail.data == <<0xFF, 0xD8, 0xFF, 0xD9>>
    assert {:repeated_ifd_offset, 8} in result.warnings
  end

  test "invalid offsets, oversized counts, nonfinite floats, and unknown types remain diagnostic" do
    fields = [
      be_entry(10, 2, 10, <<0xFFFFFFFF::32>>),
      be_entry(11, 4, 0xFFFFFFFF, <<0::32>>),
      be_entry(12, 11, 1, <<0x7FC00000::32>>),
      be_entry(13, 99, 1, <<12::32>>)
    ]

    tiff = IO.iodata_to_binary([<<"MM", 42::16, 8::32, 4::16>>, fields, <<0::32>>])
    assert {:ok, result} = Exif.parse(tiff)
    assert {:invalid_value_offset, 10} in result.warnings
    assert {:value_limit_reached, 11} in result.warnings
    assert {:unknown_field_type, 13, 99} in result.warnings
    assert Enum.at(hd(result.directories).entries, 2).value == %{ieee754_bits: 0x7FC00000}
    assert {:error, :invalid_tiff_header} = Exif.parse(<<"MM", 0::16>>)

    for length <- 0..byte_size(tiff),
        do: assert(match?({_, _}, Exif.parse(binary_part(tiff, 0, length))))
  end
end
