defmodule FormatParser.Font.SFNTExtras do
  @moduledoc """
  SFNT color, bitmap, SVG, hinting and signature descriptors. No glyph
  outline/bitmap/SVG program interpretation, signature verification or
  embedded-code execution.
  """
  import Bitwise
  alias FormatParser.Font.SFNT
  @max_items 1024
  @max_palettes 256
  @max_colors 4096

  @doc "Reads present additional table headers and opaque program inventory."
  @spec parse(map(), map()) :: {map(), list()}
  def parse(state, names) do
    parsers = [
      {"COLR", &colr/1},
      {"CPAL", &cpal(&1, names)},
      {"SVG ", &svg/1},
      {"EBLC", &bitmap_locations/1},
      {"CBLC", &bitmap_locations/1},
      {"sbix", &sbix/1},
      {"gasp", &gasp/1},
      {"hdmx", &hdmx/1},
      {"LTSH", &ltsh/1},
      {"VDMX", &vdmx/1},
      {"DSIG", &dsig/1},
      {"PCLT", &pclt/1},
      {"gvar", &gvar/1}
    ]

    {descriptors, warnings} =
      Enum.reduce(parsers, {%{}, []}, fn {tag, fun}, {acc, ws} ->
        case SFNT.table(state, tag) do
          nil ->
            {acc, ws}

          data ->
            {value, valid} = fun.(data)

            {Map.put(acc, tag, value),
             if(valid, do: ws, else: [{tag, :invalid_or_limited_sfnt_extra} | ws])}
        end
      end)

    tags =
      ~w(glyf loca fpgm prep gvar HVAR VVAR MVAR cvar CFF CFF2 EBDT CBDT EBSC COLR CPAL sbix DSIG)

    tags = tags ++ ["cvt ", "SVG "]

    opaque =
      Map.new(
        for tag <- tags, item = SFNT.descriptor(state, tag), do: {tag, %{length: item.length}}
      )

    {Map.put(descriptors, :table_presence, opaque), warnings}
  end

  defp colr(
         <<version::16, bases::16, base_offset::32, layer_offset::32, layers::16, rest::binary>> =
           data
       )
       when version in [0, 1] do
    value = %{version: version, base_glyph_count: bases, layer_count: layers}

    valid =
      (bases == 0 or bounded?(data, base_offset, bases * 6)) and
        (layers == 0 or bounded?(data, layer_offset, layers * 4))

    if version == 1, do: colr_v1(data, rest, value, valid), else: {value, valid}
  end

  defp colr(_), do: {%{}, false}

  defp colr_v1(
         data,
         <<base::32, layer::32, clip::32, map::32, store::32, _::binary>>,
         value,
         valid
       ) do
    offsets = %{
      base_glyph_list: base,
      layer_list: layer,
      clip_list: clip,
      delta_set_index_map: map,
      item_variation_store: store
    }

    counts = %{
      base_glyph_paint_count: if(base > 0, do: u32(data, base)),
      paint_layer_count: if(layer > 0, do: u32(data, layer))
    }

    valid =
      valid and Enum.all?(Map.values(offsets), &(&1 == 0 or (&1 >= 34 and bounded?(data, &1, 4)))) and
        color_list_valid?(data, base, counts.base_glyph_paint_count, 6) and
        color_list_valid?(data, layer, counts.paint_layer_count, 4)

    {Map.merge(value, Map.put(counts, :descriptor_offsets, offsets)), valid}
  end

  defp colr_v1(_, _, value, _), do: {value, false}

  defp color_list_valid?(_, 0, nil, _), do: true

  defp color_list_valid?(data, offset, count, size) when is_integer(count),
    do: bounded?(data, offset, 4 + count * size)

  defp color_list_valid?(_, _, _, _), do: false

  defp cpal(
         <<version::16, entries::16, palettes::16, colors::16, offset::32, rest::binary>> = data,
         names
       )
       when version in [0, 1] and palettes <= @max_palettes and colors <= @max_colors and
              byte_size(rest) >= palettes * 2 do
    <<indices::binary-size(palettes * 2), tail::binary>> = rest
    starts = for <<n::16 <- indices>>, do: n
    records = SFNT.slice(data, offset, colors * 4)

    minimum = 12 + palettes * 2 + if(version == 1, do: 12, else: 0)

    if valid_palette?(offset, minimum, records, starts, entries, colors) do
      palette_colors = for <<b, g, r, a <- records>>, do: %{red: r, green: g, blue: b, alpha: a}

      value = %{
        version: version,
        entries_per_palette: entries,
        palette_count: palettes,
        color_record_count: colors,
        palette_start_indices: starts,
        colors: palette_colors
      }

      cpal_more(data, version, tail, value, names)
    else
      {%{version: version, palette_count: palettes, color_record_count: colors}, false}
    end
  end

  defp cpal(_, _), do: {%{}, false}

  defp valid_palette?(offset, minimum, records, starts, entries, colors) do
    offset >= minimum and is_binary(records) and Enum.all?(starts, &(&1 + entries <= colors))
  end

  defp cpal_more(_, 0, _, value, _), do: {value, true}

  defp cpal_more(data, 1, <<types::32, labels::32, entry_labels::32, _::binary>>, value, names) do
    count = value.palette_count

    extra = %{
      palette_types: optional_words(data, types, count, 4),
      palette_labels: labels(data, labels, count, names),
      entry_labels: labels(data, entry_labels, min(value.entries_per_palette, @max_colors), names)
    }

    valid =
      (types == 0 or is_list(extra.palette_types)) and
        (labels == 0 or is_list(extra.palette_labels)) and
        (entry_labels == 0 or is_list(extra.entry_labels))

    {Map.merge(value, extra), valid}
  end

  defp cpal_more(_, _, _, value, _), do: {value, false}

  defp labels(data, offset, count, names) do
    case optional_words(data, offset, count, 2) do
      ids when is_list(ids) -> Enum.map(ids, fn id -> %{name_id: id, name: names[id]} end)
      _ -> nil
    end
  end

  defp optional_words(_, 0, _, _), do: nil

  defp optional_words(data, offset, count, unit) do
    case SFNT.slice(data, offset, count * unit) do
      records when is_binary(records) -> for <<n::size(unit * 8) <- records>>, do: n
      _ -> nil
    end
  end

  defp svg(<<version::16, offset::32, _reserved::32, _::binary>> = data) do
    with <<count::16>> <- SFNT.slice(data, offset, 2),
         true <- count <= @max_items,
         records when is_binary(records) <- SFNT.slice(data, offset + 2, count * 12) do
      items =
        for <<first::16, last::16, doc::32, size::32 <- records>>,
          do: %{
            first_glyph_id: first,
            last_glyph_id: last,
            offset: offset + doc,
            length: size,
            valid: first <= last and doc >= 2 + count * 12 and bounded?(data, offset + doc, size)
          }

      {%{version: version, document_count: count, documents: items}, Enum.all?(items, & &1.valid)}
    else
      _ -> {%{version: version}, false}
    end
  end

  defp svg(_), do: {%{}, false}

  defp bitmap_locations(<<version::32, count::32, rest::binary>> = data)
       when count <= @max_items and count * 48 <= byte_size(rest) do
    records = binary_part(rest, 0, count * 48)

    strikes =
      for <<offset::32, size::32, subtables::32, color::32, _metrics::binary-24, first::16,
            last::16, x, y, depth, flags::signed-8 <- records>>,
          do: %{
            index_offset: offset,
            index_table_size: size,
            index_subtable_count: subtables,
            color_reference: color,
            first_glyph_id: first,
            last_glyph_id: last,
            ppem_x: x,
            ppem_y: y,
            bit_depth: depth,
            flags: flags
          }

    valid =
      Enum.all?(
        strikes,
        &(&1.first_glyph_id <= &1.last_glyph_id and
            bounded?(data, &1.index_offset, &1.index_table_size))
      )

    {%{version: version, strike_count: count, strikes: strikes}, valid}
  end

  defp bitmap_locations(_), do: {%{}, false}

  defp sbix(<<version::16, flags::16, count::32, rest::binary>> = data)
       when count <= @max_items and count * 4 <= byte_size(rest) do
    records = binary_part(rest, 0, count * 4)

    {strikes, valid} =
      for(<<offset::32 <- records>>, do: offset)
      |> Enum.map_reduce(true, fn offset, acc ->
        case SFNT.slice(data, offset, 4) do
          <<ppem::16, ppi::16>> when offset >= 8 + count * 4 ->
            {%{offset: offset, ppem: ppem, ppi: ppi}, acc}

          _ ->
            {%{offset: offset}, false}
        end
      end)

    {%{version: version, flags: flags, strike_count: count, strikes: strikes}, valid}
  end

  defp sbix(_), do: {%{}, false}

  defp gasp(<<version::16, count::16, rest::binary>>)
       when count <= @max_items and count * 4 <= byte_size(rest) do
    records = binary_part(rest, 0, count * 4)

    ranges =
      for <<max_ppem::16, behavior::16 <- records>>,
        do: %{
          maximum_ppem: max_ppem,
          behavior: behavior,
          gridfit: band(behavior, 1) != 0,
          grayscale: band(behavior, 2) != 0,
          symmetric_gridfit: band(behavior, 4) != 0,
          symmetric_smoothing: band(behavior, 8) != 0
        }

    {%{version: version, range_count: count, ranges: ranges}, true}
  end

  defp gasp(_), do: {%{}, false}

  defp hdmx(<<version::16, count::signed-16, size::32, rest::binary>>) when count >= 0,
    do:
      {%{version: version, record_count: count, record_size: size},
       count * size <= byte_size(rest)}

  defp hdmx(_), do: {%{}, false}

  defp ltsh(<<version::16, count::16, rest::binary>>),
    do: {%{version: version, glyph_count: count}, count <= byte_size(rest)}

  defp ltsh(_), do: {%{}, false}

  defp vdmx(<<version::16, groups::16, ratios::16, rest::binary>>),
    do:
      {%{version: version, group_count: groups, ratio_count: ratios},
       ratios * 6 <= byte_size(rest)}

  defp vdmx(_), do: {%{}, false}

  defp dsig(<<version::32, count::16, flags::16, rest::binary>>),
    do: {%{version: version, signature_count: count, flags: flags}, count * 12 <= byte_size(rest)}

  defp dsig(_), do: {%{}, false}

  defp pclt(
         <<version::32, font_number::32, pitch::16, xheight::16, style::16, family::16, cap::16,
           symbol::16, typeface::binary-16, charset::binary-8, filename::binary-6,
           stroke::signed-8, width::signed-8, serif, _reserved, _::binary>>
       ) do
    {%{
       version: version,
       font_number: font_number,
       pitch: pitch,
       x_height: xheight,
       style: style,
       type_family: family,
       cap_height: cap,
       symbol_set: symbol,
       typeface: text(typeface),
       character_complement: Base.encode16(charset),
       file_name: text(filename),
       stroke_weight: stroke,
       width_type: width,
       serif_style: serif
     }, true}
  end

  defp pclt(_), do: {%{}, false}
  defp text(data), do: if(String.valid?(data), do: String.trim_trailing(data, <<0>>))

  defp gvar(
         <<major::16, minor::16, axes::16, tuples::16, shared::32, glyphs::16, flags::16,
           offset::32, rest::binary>> = data
       ) do
    size = if band(flags, 1) != 0, do: 4, else: 2

    valid =
      (glyphs + 1) * size <= byte_size(rest) and
        bounded?(data, shared, tuples * axes * 2) and offset <= byte_size(data)

    {%{
       version: {major, minor},
       axis_count: axes,
       shared_tuple_count: tuples,
       glyph_count: glyphs,
       long_offsets: size == 4
     }, valid}
  end

  defp gvar(_), do: {%{}, false}

  defp bounded?(data, offset, size),
    do: offset >= 0 and size >= 0 and offset + size <= byte_size(data)

  defp u32(data, offset) do
    case SFNT.slice(data, offset, 4) do
      <<n::32>> -> n
      _ -> nil
    end
  end
end
