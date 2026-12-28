defmodule FormatParser.FONMetadataTest do
  use ExUnit.Case, async: true

  defp fixture, do: File.read!("priv/test-generated-fon.fon")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp patch(data, offset, replacement) do
    size = byte_size(replacement)
    <<before::binary-size(offset), _::binary-size(size), rest::binary>> = data
    before <> replacement <> rest
  end

  defp font(file, index), do: Enum.at(metadata(file).font_resources, index)
  defp unknown?(file), do: not match?(%FormatParser.Font{format: :fon}, FormatParser.parse(file))

  test "existing ISO10646_Kana fixture matches FreeType WinFNT header" do
    parsed = FormatParser.parse(File.read!("priv/test.fon"))
    assert parsed.format == :fon and parsed.nature == :font
    m = parsed.intrinsics
    assert m.font_count == 1
    assert m.ne.ne_offset == 128
    assert m.ne.resource_alignment_shift == 4
    assert m.ne.segment_count == 0
    assert m.ne.resource_count == 2
    assert [%{id: 1, offset: 448, length: 3760, font: f}] = m.font_resources
    assert f.face == "ISO10646_Kana"
    assert f.version == 0x300
    assert f.declared_size == 3748
    assert f.copyright == "A. Hardtung, public domain"
    assert f.point_size == 8 and f.horizontal_resolution == 96 and f.vertical_resolution == 96
    assert f.pixel_width == 6 and f.pixel_height == 10 and f.ascent == 8
    assert f.weight == 400 and f.charset == 1
    assert f.first_character == 32 and f.last_character == 255 and f.character_count == 224
    assert f.glyph_inventory.declared_glyph_bytes == 2240
    assert f.glyph_inventory.entry_size == 6
    assert m.warnings == [{1, :missing_fnt_bitmap_sentinel}]

    assert [
             %{
               name: "FONTDIR",
               directory: %{declared_count: 1, entries: [%{face: "ISO10646_Kana"}]}
             }
           ] = m.font_directories
  end

  test "original two-face v2/v3 FON matches independently validated metadata" do
    m = metadata(fixture())
    assert m.complete and m.font_count == 2
    assert [%{id: 1, font: a}, %{id: 2, font: b}] = m.font_resources
    assert a.face == "Synthetic Two"
    assert a.version == 0x200 and a.declared_size == 172
    assert a.pixel_height == 8 and a.pixel_width == 0 and a.variable_pitch

    assert a.glyph_inventory == %{
             entry_size: 4,
             entry_count: 3,
             sentinel_present: true,
             minimum_width: 5,
             maximum_width: 7,
             zero_width_count: 0,
             declared_glyph_bytes: 24,
             maximum_glyph_bytes: 8
           }

    assert b.face == "Synthetic Three"
    assert b.version == 0x300 and b.declared_size == 218
    assert b.pixel_width == 6 and b.pixel_height == 10
    assert b.weight == 700 and b.charset_name == :east_european
    assert b.format_flag_names == [:fixed, :one_color]
    assert b.glyph_inventory.declared_glyph_bytes == 30
    assert a.character_count == 3 and b.character_count == 3

    assert [%{directory: %{declared_count: 2, entries: [%{ordinal: 1}, %{ordinal: 2}]}}] =
             m.font_directories
  end

  test "ordinary DOS, PE, code-bearing NE, other resources and standalone FNT are not misclassified" do
    file = fixture()
    resource = font(file, 0)
    standalone = binary_part(file, resource.offset, resource.font.declared_size)

    for candidate <- [
          "MZ",
          <<"MZ", 0::size(62 * 8)>>,
          patch(file, 64, <<"PE", 0, 0>>),
          patch(file, 64 + 0x1C, <<1::little-16>>),
          patch(file, 64 + 0x14, <<1::little-32>>),
          patch(file, 64 + 0x36, <<1>>),
          patch(file, 150, <<0x8003::little-16>>),
          standalone
        ] do
      assert unknown?(candidate)
    end
  end

  test "FNT device, style, defaults and vector table use bounded descriptors" do
    file = fixture()
    offset = font(file, 1).offset

    changed =
      file
      |> patch(offset + 66, <<1::little-16>>)
      |> patch(offset + 80, <<1, 1, 1>>)
      |> patch(offset + 90, <<1>>)
      |> patch(offset + 97, <<1, 2>>)
      |> patch(
        offset + 148,
        <<0::little-16, 5::little-16, 2::little-16, 6::little-16, 4::little-16, 7::little-16,
          6::little-16, 0::little-16>>
      )

    f = font(changed, 1).font
    assert f.outline_type == :vector and f.variable_pitch
    assert f.italic and f.underline and f.strikeout
    assert f.default_character == 66 and f.break_character == 67
    assert f.glyph_inventory.declared_glyph_bytes == 6
    assert f.glyph_inventory.maximum_glyph_bytes == 2
    assert f.glyph_inventory.sentinel_present
    refute Map.has_key?(f.glyph_inventory, :strokes)

    # Reuse the resource alignment padding for a real bounded device label.
    with_device =
      file
      |> patch(offset + 2, <<222::little-32>>)
      |> patch(offset + 101, <<218::little-32>>)
      |> patch(offset + 218, <<"DEV", 0>>)

    assert font(with_device, 1).font.device == "DEV"

    fixed = patch(changed, offset + 66, <<4::little-16>>)
    assert font(fixed, 1).font.external_bitmap
    assert font(fixed, 1).font.glyph_inventory == nil
    assert {2, :external_fnt_bitmap_not_read} in metadata(fixed).warnings

    color = patch(file, offset + 118, <<0x81::little-32>>)
    assert font(color, 1).font.format_flag_names == [:fixed, :rgb_color]
    assert font(color, 1).font.glyph_inventory == nil
    assert {2, :unsupported_fnt_color_or_abc_glyphs} in metadata(color).warnings
  end

  test "font names cannot point inside header/character table or unverified glyph extents" do
    file = fixture()
    offset = font(file, 1).offset
    bad = patch(file, offset + 105, <<148::little-32>>)
    assert font(bad, 1).font.face == nil
    assert {2, {:face, :invalid_fnt_name_offset}} in metadata(bad).warnings

    bad = patch(file, offset + 150, <<0xFFFFFFFF::little-32>>)
    assert font(bad, 1).font.glyph_inventory == nil
    assert {2, :invalid_fnt_glyph_extent} in metadata(bad).warnings

    # Bad device offset outside the declared size must not inspect NE padding.
    bad = patch(file, offset + 101, <<0xFFFFFFFF::little-32>>)
    assert font(bad, 1).font.device == nil

    assert {2, {:device, :unverified_fnt_name_extent}} in metadata(bad).warnings or
             {2, {:device, :invalid_fnt_name_offset}} in metadata(bad).warnings
  end

  test "bad resource ranges, overlapping resources, malformed table and shift limits" do
    file = fixture()
    m = metadata(patch(file, 170, <<0xFFFF::little-16>>))
    assert m.font_count == 1
    assert {:font, 2, :invalid_fon_resource_range} in m.warnings
    assert Enum.at(m.font_resources, 1).font == nil

    # Second resource is placed on top of the FONTDIR, leaving the first font readable.
    m = metadata(patch(file, 170, <<13::little-16>>))
    assert m.font_count == 1
    assert {:font, 2, :overlapping_fon_resource} in m.warnings
    assert {:font_directory, 1, :overlapping_fon_resource} in m.warnings

    for bad <- [
          patch(file, 60, <<0xFFFFFFFF::little-32>>),
          patch(file, 128, <<65_535::little-16>>),
          patch(file, 152, <<65_535::little-16>>),
          patch(file, 64 + 0x26, <<0xFFFF::little-16>>)
        ] do
      assert unknown?(bad)
    end
  end

  test "fontdir mismatches and invalid counts are visible without invalidating good font resources" do
    file = fixture()
    dir = hd(metadata(file).font_directories)
    m = metadata(patch(file, dir.offset + 4 + 2, <<1::little-32>>))
    assert {1, :fon_directory_header_mismatch} in m.warnings
    assert m.font_count == 2

    m = metadata(patch(file, dir.offset, <<65_535::little-16>>))
    assert :invalid_or_limited_fon_font_directory in m.warnings
    assert m.font_count == 2
    m = metadata(patch(file, 176, <<0x8001::little-16>>))
    assert :duplicate_fon_resource_identifier in m.warnings
  end

  test "bad FNT version, size and character ranges preserve other valid faces" do
    file = fixture()
    offset = font(file, 1).offset

    for bad <- [
          patch(file, offset, <<0x100::little-16>>),
          patch(file, offset + 2, <<0xFFFFFFFF::little-32>>),
          patch(file, offset + 95, <<200, 1>>),
          patch(file, offset + 88, <<0::little-16>>)
        ] do
      m = metadata(bad)
      assert m.font_count == 1
      assert {2, :invalid_or_truncated_fnt_header} in m.warnings
    end
  end

  test "truncated library prefixes and seeded malformed DOS headers never raise" do
    file = fixture()

    for n <- 2..byte_size(file), rem(n, 5) == 2 do
      result = FormatParser.parse(binary_part(file, 0, n))
      assert match?(%FormatParser.Font{format: :fon}, result) or result == {:error, "Unknown"}
    end

    :rand.seed(:exsss, {52, 33, 99})

    for n <- 0..128 do
      body = for _ <- 1..max(n, 1), into: <<>>, do: <<:rand.uniform(256) - 1>>
      assert unknown?("MZ" <> body)
    end

    assert FormatParser.parse(File.read!("priv/test.ttf")).format == :ttf
  end
end
