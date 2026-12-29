defmodule FormatParser.TTFMetadataTest do
  use ExUnit.Case, async: true
  import Bitwise

  defp old, do: File.read!("priv/test.ttf")
  defp fixture, do: File.read!("priv/test-generated-metadata.ttf")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp entries(<<_::32, count::16, _::binary-6, rest::binary>>) do
    <<records::binary-size(count * 16), _::binary>> = rest

    for <<tag::binary-4, _checksum::32, offset::32, length::32 <- records>>,
      do: {tag, offset, length}
  end

  defp entry(file, tag), do: Enum.find(entries(file), fn {t, _, _} -> t == tag end)
  defp table_offset(file, tag), do: elem(entry(file, tag), 1)
  defp table_length(file, tag), do: elem(entry(file, tag), 2)

  defp record_offset(file, tag),
    do: 12 + 16 * Enum.find_index(entries(file), fn {t, _, _} -> t == tag end)

  defp patch(binary, offset, data) do
    size = byte_size(data)
    <<before::binary-size(offset), _::binary-size(size), after_data::binary>> = binary
    before <> data <> after_data
  end

  defp padded(data), do: data <> :binary.copy(<<0>>, rem(4 - rem(byte_size(data), 4), 4))
  defp checksum(data), do: padded(data) |> sum_words()

  defp sum_words(data),
    do: for(<<n::32 <- data>>, reduce: 0, do: (acc -> band(acc + n, 0xFFFFFFFF)))

  # Build a standalone SFNT using the test specimen's original tables and explicit replacement
  # fixtures. Checksums are independent of implementation code.
  defp replace_tables(file, replacements) do
    tables =
      Map.new(entries(file), fn {tag, offset, length} ->
        {tag, binary_part(file, offset, length)}
      end)

    tables = Map.merge(tables, replacements)
    tables = Map.update!(tables, "head", &patch(&1, 8, <<0::32>>))
    count = map_size(tables)
    exponent = :math.log2(count) |> floor()
    search = 16 * bsl(1, exponent)
    header = <<0x00010000::32, count::16, search::16, exponent::16, count * 16 - search::16>>

    {directory, bodies, _} =
      tables
      |> Enum.sort()
      |> Enum.reduce({[], [], 12 + 16 * count}, fn {tag, data}, {records, chunks, offset} ->
        body = padded(data)
        record = <<tag::binary-4, checksum(data)::32, offset::32, byte_size(data)::32>>
        {[record | records], [body | chunks], offset + byte_size(body)}
      end)

    result = IO.iodata_to_binary([header, Enum.reverse(directory), Enum.reverse(bodies)])
    offset = table_offset(result, "head") + 8
    patch(result, offset, <<band(0xB1B0AFBA - checksum(result), 0xFFFFFFFF)::32>>)
  end

  defp cmap(subtable, platform \\ 0, encoding \\ 4),
    do: <<0::16, 1::16, platform::16, encoding::16, 12::32, subtable::binary>>

  test "existing TrueType fixture matches fontTools independently" do
    parsed = FormatParser.parse(old())
    assert parsed.format == :ttf and parsed.nature == :font
    m = parsed.intrinsics
    assert m.checksum_valid and Enum.all?(m.tables, & &1.checksum_valid)
    assert m.names.preferred.family == "Sixty"
    assert m.names.preferred.postscript_name == "Sixty"
    assert m.glyph_count == 227
    assert m.metrics["head"].units_per_em == 1000
    assert m.metrics["head"].bounding_box == %{x_min: -107, y_min: -250, x_max: 766, y_max: 800}
    assert m.metrics["OS/2"].weight_class == 700
    assert m.metrics["OS/2"].embedding_flags == [:preview_print]
    assert m.metrics["hhea"].long_metric_count == 138
    assert m.cmap.unicode_codepoint_count == 229 and m.cmap.coverage_complete
    assert [%{pair_count: 500}] = m.layout["kern"].subtables
    assert m.glyph_inventory.loca.encoded_glyph_bytes == 9500
    assert m.extras.table_presence["fpgm"].length == 20
    # The source contains nonconformant search parameters and a terminal sentinel.
    assert :invalid_sfnt_search_parameters in m.warnings
    assert :nonconformant_sfnt_cmap_sentinel in m.warnings
  end

  test "independent original variable/color TTF with supplemental charset, layout and opaque SVG" do
    m = metadata(fixture())
    assert m.complete and m.warnings == [] and m.checksum_valid
    assert m.glyph_count == 6 and m.table_count == 25
    assert m.names.preferred.family == "Synthetic Geometry"
    assert m.names.preferred.license == "Public-domain synthetic fixture"
    assert m.names.preferred.license_url == "https://example.invalid/license"
    assert Enum.any?(m.names.records, &(&1.name_id == 1 and &1.value == "Geometría sintética"))
    assert m.metrics["OS/2"].embedding_flags == [:preview_print, :no_subsetting]
    assert m.metrics["head"].units_per_em == 1000
    assert m.glyph_inventory.horizontal_metrics.maximum_advance == 600
    assert m.glyph_inventory.vertical_metrics.maximum_advance == 1000
    assert m.glyph_inventory.loca.empty_glyph_count == 1
    assert m.cmap.unicode_ranges == [{32, 32}, {65, 65}, {86, 86}, {913, 913}, {128_512, 128_512}]
    assert m.cmap.unicode_codepoint_count == 5 and m.cmap.coverage_complete

    assert %{
             variation_selectors: [
               %{default_code_count: 1, nondefault_mapping_count: 1, selector: 0xFE0F}
             ]
           } =
             Enum.find(m.cmap.subtables, &(&1.format == 14))

    assert [%{tag: "salt", lookup_count: 1}] = m.layout["GSUB"].features
    assert [%{tag: "kern"}] = m.layout["GPOS"].features
    assert [%{type: 2, subtable_count: 1}] = m.layout["GPOS"].lookups
    assert m.layout["GDEF"].glyph_classes.glyph_count == 3

    assert [%{name: "Weight", minimum: 100.0, default: 400.0, maximum: 900.0}, %{tag: "wdth"}] =
             m.variations["fvar"].axes

    assert [%{name: "Bold", coordinates: %{"wght" => 700.0}}, %{name: "Condensed"}] =
             m.variations["fvar"].instances

    assert m.variations["STAT"].axis_value_count == 4
    assert m.variations["avar"].axis_count == 2
    assert m.extras["CPAL"].palette_count == 2
    assert [%{name: "Light"}, %{name: "Dark"}] = m.extras["CPAL"].palette_labels
    assert m.extras["COLR"].layer_count == 2
    assert [%{ppem: 16, ppi: 72}] = m.extras["sbix"].strikes
    assert m.extras["SVG "].document_count == 1
    assert m.extras["gasp"].range_count == 2
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE-SVG-PAYLOAD"
  end

  test "cmap format 13 arithmetic coverage excludes surrogates without expansion" do
    # A last-resort mapping covering the entire Unicode domain with one glyph.
    subtable = <<13::16, 0::16, 28::32, 0::32, 1::32, 0::32, 0x10FFFF::32, 1::32>>
    m = metadata(replace_tables(fixture(), %{"cmap" => cmap(subtable)}))
    assert m.complete and m.checksum_valid
    assert m.cmap.unicode_ranges == [{0, 0xD7FF}, {0xE000, 0x10FFFF}]
    assert m.cmap.unicode_codepoint_count == 1_112_064
    assert [%{group_count: 1, mapped_code_count: 1_114_112}] = m.cmap.subtables
  end

  test "cmap formats 0 and 10, direct format 12 clipping and invalid group bounds" do
    array = patch(:binary.copy(<<0>>, 256), 65, <<1, 2>>)
    zero = <<0::16, 262::16, 0::16, array::binary>>
    m = metadata(replace_tables(fixture(), %{"cmap" => cmap(zero, 0, 0)}))
    assert m.cmap.unicode_ranges == [{65, 66}]
    ten = <<10::16, 0::16, 28::32, 0::32, 0x10000::32, 4::32, 1::16, 0::16, 2::16, 6::16>>
    m = metadata(replace_tables(fixture(), %{"cmap" => cmap(ten)}))
    assert m.cmap.unicode_ranges == [{0x10000, 0x10000}, {0x10002, 0x10002}]
    twelve = <<12::16, 0::16, 28::32, 0::32, 1::32, 0x10000::32, 0x10FFFF::32, 1::32>>
    m = metadata(replace_tables(fixture(), %{"cmap" => cmap(twelve)}))
    assert m.cmap.unicode_ranges == [{0x10000, 0x10004}]
    invalid = patch(twelve, 12, <<0xFFFFFFFF::32>>)
    m = metadata(replace_tables(fixture(), %{"cmap" => cmap(invalid)}))
    refute m.cmap.coverage_complete
    assert :invalid_sfnt_cmap_coverage in m.warnings
  end

  test "name format 1 language tag and unsupported/invalid encoded text remain bounded" do
    english = :unicode.characters_to_binary("Localized", :utf8, {:utf16, :big})
    tag = :unicode.characters_to_binary("en-US", :utf8, {:utf16, :big})
    secret = "PRIVATE-NAME-PAYLOAD"
    storage = english <> tag <> secret <> <<0xD8, 0x00>>
    size = byte_size(english)
    tag_size = byte_size(tag)

    records =
      <<3::16, 1::16, 0x8000::16, 1::16, size::16, 0::16, 1::16, 1::16, 0::16, 2::16,
        byte_size(secret)::16, size + tag_size::16, 3::16, 1::16, 0x409::16, 4::16, 2::16,
        size + tag_size + byte_size(secret)::16>>

    name =
      <<1::16, 3::16, 48::16, records::binary, 1::16, tag_size::16, size::16, storage::binary>>

    m = metadata(replace_tables(fixture(), %{"name" => name}))
    assert m.names.language_tags[0x8000] == "en-US"
    assert m.names.preferred.family == "Localized"

    assert [
             %{value: "Localized", language_tag: "en-US"},
             %{value: nil, encoding: :unsupported},
             %{value: nil}
           ] =
             m.names.records

    assert :invalid_sfnt_name_string in m.warnings
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ secret
  end

  test "COLR v1, bitmap location and signature descriptors without reading payload" do
    # BaseGlyphList at 34 followed by LayerList at 44, each with declared counts.
    colr =
      <<1::16, 0::16, 0::32, 0::32, 0::16, 34::32, 44::32, 0::32, 0::32, 0::32, 1::32, 2::16,
        10::32, 2::32, 12::32, 13::32, 0, 0>>

    strike = <<56::32, 8::32, 1::32, 0::32, 0::192, 1::16, 3::16, 16, 16, 32, 1>>
    cblc = <<0x00030000::32, 1::32, strike::binary, 0::64>>
    dsig = <<1::32, 1::16, 0::16, 1::32, 13::32, 20::32, "SECRET-SIGN!">>
    m = metadata(replace_tables(fixture(), %{"COLR" => colr, "CBLC" => cblc, "DSIG" => dsig}))
    assert m.extras["COLR"].base_glyph_paint_count == 1
    assert m.extras["COLR"].paint_layer_count == 2
    assert [%{ppem_x: 16, ppem_y: 16, bit_depth: 32}] = m.extras["CBLC"].strikes
    assert m.extras["DSIG"].signature_count == 1
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET-SIGN!"
  end

  test "duplicate/overlap/invalid tag and offsets are not read as metadata" do
    file = fixture()
    m = metadata(patch(file, record_offset(file, "name"), "head"))
    assert {"head", :duplicate_sfnt_tag} in m.warnings
    assert m.metrics["head"] == nil
    m = metadata(patch(file, record_offset(file, "name") + 8, <<table_offset(file, "head")::32>>))
    assert {"name", :overlapping_sfnt_table} in m.warnings
    assert m.names == %{}
    m = metadata(patch(file, record_offset(file, "name"), <<255, 0, 0, 0>>))
    assert {"FF000000", :invalid_sfnt_table} in m.warnings
    m = metadata(patch(file, record_offset(file, "name") + 8, <<0xFFFFFFFF::32>>))
    assert {"name", :invalid_sfnt_table} in m.warnings and m.names == %{}
    m = metadata(patch(file, table_offset(file, "post") + 6, <<0x12, 0x34>>))
    assert {"post", :sfnt_table_checksum_mismatch} in m.warnings
    assert :sfnt_file_checksum_mismatch in m.warnings
  end

  test "invalid loca offsets, malformed variable axis count, layout and bitmap header bounds" do
    file = fixture()

    m =
      metadata(
        patch(file, table_offset(file, "loca") + table_length(file, "loca") - 2, <<0xFFFF::16>>)
      )

    assert :invalid_sfnt_loca_offsets in m.warnings and m.glyph_inventory.loca == nil
    m = metadata(patch(file, table_offset(file, "fvar") + 8, <<0xFFFF::16>>))
    assert {"fvar", :invalid_sfnt_fvar} in m.warnings
    m = metadata(patch(file, table_offset(file, "GSUB") + 4, <<0xFFFF::16>>))
    assert {"GSUB", :invalid_or_limited_sfnt_layout} in m.warnings
    m = metadata(patch(file, table_offset(file, "CPAL") + 4, <<0xFFFF::16>>))
    assert {"CPAL", :invalid_or_limited_sfnt_extra} in m.warnings
  end

  test "directory limit, prefix truncation, non-TTF discrimination, seeded mutations" do
    m = metadata(<<0x00010000::32, 0xFFFF::16, 0::48>>)
    assert :sfnt_table_limit in m.warnings and m.tables == []
    file = fixture()

    for n <- 4..80 do
      m = metadata(binary_part(file, 0, n))
      refute m.complete
    end

    assert FormatParser.parse(File.read!("priv/test.otf")).format == :otf
    refute match?(%FormatParser.Font{format: :ttf}, FormatParser.parse("true"))
    refute match?(%FormatParser.Font{format: :ttf}, FormatParser.parse(<<"ttcf", 0::64>>))
    :rand.seed(:exsss, {42, 17, 91})

    for _ <- 1..128 do
      pos = 4 + :rand.uniform(byte_size(file) - 8)
      m = metadata(patch(file, pos, <<:rand.uniform(0xFFFFFFFF)::32>>))
      assert is_boolean(m.complete)
    end
  end
end
