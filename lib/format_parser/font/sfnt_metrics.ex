defmodule FormatParser.Font.SFNTMetrics do
  @moduledoc """
  SFNT global font, horizontal/vertical metric, OS/2 and PostScript headers.
  Does not read glyph outlines or glyph programs.
  """
  import Bitwise
  alias FormatParser.Font.SFNT

  @doc "Reads the selected global metric headers and returns diagnostic warnings."
  @spec parse(map()) :: {map(), list()}
  def parse(state) do
    parsers = [
      {"head", &head/1, true},
      {"maxp", &maxp/1, true},
      {"hhea", &hea/1, true},
      {"vhea", &hea/1, false},
      {"OS/2", &os2/1, true},
      {"post", &post/1, true}
    ]

    Enum.reduce(parsers, {%{}, []}, fn {tag, fun, required}, {acc, warnings} ->
      case parse_table(state, tag, fun, required) do
        {value, nil} -> {Map.put(acc, tag, value), warnings}
        {value, warning} -> {Map.put(acc, tag, value), [{tag, warning} | warnings]}
      end
    end)
  end

  defp parse_table(state, tag, fun, required) do
    case SFNT.table(state, tag) do
      nil ->
        {nil, if(required or SFNT.descriptor(state, tag), do: :missing_or_unreadable_sfnt_metric)}

      data ->
        fun.(data)
    end
  end

  defp head(
         <<version::32, revision::signed-32, adjustment::32, magic::32, flags::16, units::16,
           created::signed-64, modified::signed-64, xmin::signed-16, ymin::signed-16,
           xmax::signed-16, ymax::signed-16, style::16, ppem::16, direction::signed-16,
           loca::signed-16, data_format::signed-16, _::binary>>
       ) do
    value = %{
      version: version,
      revision: SFNT.fixed(revision),
      checksum_adjustment: adjustment,
      magic: magic,
      units_per_em: units,
      flags: flags,
      flag_names:
        flags(flags, %{
          0 => :baseline_at_y_zero,
          1 => :left_sidebearing_at_x_zero,
          2 => :instructions_depend_on_point_size,
          3 => :integer_ppem,
          4 => :instructions_alter_advance,
          11 => :lossless_compression,
          12 => :converted_font,
          13 => :cleartype_optimized,
          14 => :last_resort
        }),
      created: mac_time(created),
      modified: mac_time(modified),
      bounding_box: %{x_min: xmin, y_min: ymin, x_max: xmax, y_max: ymax},
      mac_style: style,
      styles:
        flags(style, %{
          0 => :bold,
          1 => :italic,
          2 => :underline,
          3 => :outline,
          4 => :shadow,
          5 => :condensed,
          6 => :extended
        }),
      lowest_recommended_ppem: ppem,
      font_direction_hint: direction,
      index_to_loca_format: loca,
      glyph_data_format: data_format
    }

    warning =
      if magic != 0x5F0F3CF5 or units not in 16..16_384 or xmin > xmax or ymin > ymax or
           loca not in [0, 1],
         do: :invalid_sfnt_head

    {value, warning}
  end

  defp head(_), do: {nil, :truncated_sfnt_head}

  defp mac_time(n) do
    date =
      case DateTime.from_unix(n - 2_082_844_800) do
        {:ok, time} -> time
        _ -> nil
      end

    %{seconds_since_1904: n, utc: date}
  end

  defp maxp(<<0x00010000::32, glyphs::16, data::binary>>) do
    keys = [
      :max_points,
      :max_contours,
      :max_composite_points,
      :max_composite_contours,
      :max_zones,
      :max_twilight_points,
      :max_storage,
      :max_function_defs,
      :max_instruction_defs,
      :max_stack_elements,
      :max_instruction_size,
      :max_component_elements,
      :max_component_depth
    ]

    if byte_size(data) >= 26 do
      values = for <<n::16 <- binary_part(data, 0, 26)>>, do: n
      {%{version: 0x00010000, glyph_count: glyphs, maxima: Map.new(Enum.zip(keys, values))}, nil}
    else
      {%{version: 0x00010000, glyph_count: glyphs}, :truncated_sfnt_maxp}
    end
  end

  defp maxp(<<0x00005000::32, glyphs::16, _::binary>>),
    do: {%{version: 0x5000, glyph_count: glyphs}, nil}

  defp maxp(_), do: {nil, :invalid_sfnt_maxp}

  defp hea(
         <<version::32, ascent::signed-16, descent::signed-16, line_gap::signed-16, advance::16,
           min_first::signed-16, min_second::signed-16, extent::signed-16, rise::signed-16,
           run::signed-16, offset::signed-16, _reserved::binary-8, metric_format::signed-16,
           count::16, _::binary>>
       ) do
    {%{
       version: version,
       ascent: ascent,
       descent: descent,
       line_gap: line_gap,
       advance_max: advance,
       min_first_side_bearing: min_first,
       min_second_side_bearing: min_second,
       max_extent: extent,
       caret_slope_rise: rise,
       caret_slope_run: run,
       caret_offset: offset,
       metric_data_format: metric_format,
       long_metric_count: count
     }, nil}
  end

  defp hea(_), do: {nil, :truncated_sfnt_metric_header}

  defp os2(
         <<version::16, average::signed-16, weight::16, width::16, embedding::16,
           subsx::signed-16, subsy::signed-16, subox::signed-16, suboy::signed-16,
           supersx::signed-16, supersy::signed-16, superox::signed-16, superoy::signed-16,
           strike_size::signed-16, strike_pos::signed-16, family_class::signed-16,
           panose::binary-10, unicode1::32, unicode2::32, unicode3::32, unicode4::32,
           vendor::binary-4, selection::16, first::16, last::16, tail::binary>>
       ) do
    base = %{
      version: version,
      average_character_width: average,
      weight_class: weight,
      width_class: width,
      embedding_type: embedding,
      embedding_flags:
        flags(embedding, %{
          1 => :restricted,
          2 => :preview_print,
          3 => :editable,
          8 => :no_subsetting,
          9 => :bitmap_only
        }),
      installable_embedding: band(embedding, 0xE) == 0,
      subscript: %{x_size: subsx, y_size: subsy, x_offset: subox, y_offset: suboy},
      superscript: %{x_size: supersx, y_size: supersy, x_offset: superox, y_offset: superoy},
      strikeout: %{size: strike_size, position: strike_pos},
      family_class: family_class,
      panose: :binary.bin_to_list(panose),
      unicode_range_bits: [unicode1, unicode2, unicode3, unicode4],
      vendor_id: if(String.valid?(vendor), do: vendor, else: Base.encode16(vendor)),
      selection: selection,
      selection_flags:
        flags(selection, %{
          0 => :italic,
          1 => :underscore,
          2 => :negative,
          3 => :outlined,
          4 => :strikeout,
          5 => :bold,
          6 => :regular,
          7 => :use_typographic_metrics,
          8 => :wws,
          9 => :oblique
        }),
      first_character_index: first,
      last_character_index: last
    }

    os2_more(base, tail)
  end

  defp os2(_), do: {nil, :truncated_sfnt_os2}

  defp os2_more(
         base,
         <<asc::signed-16, desc::signed-16, gap::signed-16, winasc::16, windesc::16,
           tail::binary>>
       ) do
    value =
      Map.merge(base, %{
        typographic_ascent: asc,
        typographic_descent: desc,
        typographic_line_gap: gap,
        windows_ascent: winasc,
        windows_descent: windesc
      })

    os2_codepages(value, tail)
  end

  defp os2_more(%{version: 0} = base, <<>>), do: {base, :short_sfnt_os2_version_zero}
  defp os2_more(base, _), do: {base, :truncated_sfnt_os2_metrics}

  defp os2_codepages(%{version: 0} = base, _), do: {base, nil}

  defp os2_codepages(base, <<cp1::32, cp2::32, tail::binary>>),
    do: os2_sizes(Map.put(base, :codepage_range_bits, [cp1, cp2]), tail)

  defp os2_codepages(base, _), do: {base, :truncated_sfnt_os2_codepages}

  defp os2_sizes(%{version: 1} = base, _), do: {base, nil}

  defp os2_sizes(
         base,
         <<x::signed-16, cap::signed-16, default::16, break::16, context::16, tail::binary>>
       ) do
    value =
      Map.merge(base, %{
        x_height: x,
        cap_height: cap,
        default_character: default,
        break_character: break,
        maximum_context: context
      })

    os2_optical(value, tail)
  end

  defp os2_sizes(base, _), do: {base, :truncated_sfnt_os2_sizes}

  defp os2_optical(%{version: v} = base, _) when v < 5, do: {base, nil}

  defp os2_optical(base, <<lower::16, upper::16, _::binary>>),
    do:
      {Map.merge(base, %{
         lower_optical_point_size: lower / 20,
         upper_optical_point_size: upper / 20
       }), nil}

  defp os2_optical(base, _), do: {base, :truncated_sfnt_os2_optical_sizes}

  defp post(
         <<version::32, angle::signed-32, underline::signed-16, thickness::signed-16,
           fixed_pitch::32, min42::32, max42::32, min1::32, max1::32, rest::binary>>
       ) do
    count =
      case {version, rest} do
        {0x00020000, <<n::16, _::binary>>} -> n
        _ -> nil
      end

    {%{
       version: version,
       italic_angle: SFNT.fixed(angle),
       underline_position: underline,
       underline_thickness: thickness,
       fixed_pitch: fixed_pitch != 0,
       min_memory_type42: min42,
       max_memory_type42: max42,
       min_memory_type1: min1,
       max_memory_type1: max1,
       glyph_name_count: count
     }, nil}
  end

  defp post(_), do: {nil, :truncated_sfnt_post}

  defp flags(value, mapping),
    do: for({bit, label} <- Enum.sort(mapping), band(value, 1 <<< bit) != 0, do: label)
end
