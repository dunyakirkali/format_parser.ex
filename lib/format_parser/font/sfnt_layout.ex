defmodule FormatParser.Font.SFNTLayout do
  @moduledoc """
  Bounded OpenType layout, GDEF and legacy kern metadata. Records script,
  language, feature and lookup descriptors; does not execute substitutions,
  positioning, shaping steps or glyph-level adjustments.
  """
  import Bitwise
  alias FormatParser.Font.SFNT
  @max_scripts 128
  @max_languages 32
  @max_records 1024

  @doc "Reads present GSUB, GPOS, GDEF and kern metadata tables."
  @spec parse(map()) :: {map(), list()}
  def parse(state) do
    parsers = [{"GSUB", &layout/1}, {"GPOS", &layout/1}, {"GDEF", &gdef/1}, {"kern", &kern/1}]

    Enum.reduce(parsers, {%{}, []}, fn {tag, fun}, {acc, warnings} ->
      case SFNT.table(state, tag) do
        nil ->
          {acc, warnings}

        data ->
          {value, warning} = fun.(data)
          {Map.put(acc, tag, value), if(warning, do: [{tag, warning} | warnings], else: warnings)}
      end
    end)
  end

  defp layout(<<1::16, minor::16, script::16, feature::16, lookup::16, rest::binary>> = data)
       when minor in [0, 1] do
    header = if minor == 1, do: 14, else: 10
    feature_var = if minor == 1, do: u32(rest, 0), else: 0

    with true <- Enum.all?([script, feature, lookup], &(&1 >= header)),
         true <- is_integer(feature_var),
         {scripts, sv} <- scripts(data, script),
         {features, fv} <- features(data, feature),
         {lookups, lv} <- lookups(data, lookup) do
      valid = sv and fv and lv and (feature_var == 0 or feature_var + 8 <= byte_size(data))

      {%{
         version: {1, minor},
         scripts: scripts,
         features: features,
         lookups: lookups,
         script_count: length(scripts),
         feature_count: length(features),
         lookup_count: length(lookups),
         feature_variations_present: feature_var != 0
       }, if(valid, do: nil, else: :invalid_or_limited_sfnt_layout)}
    else
      _ -> {%{}, :invalid_sfnt_layout}
    end
  end

  defp layout(_), do: {%{}, :invalid_sfnt_layout}

  defp scripts(data, offset), do: tagged_list(data, offset, @max_scripts, &script/3)
  defp features(data, offset), do: tagged_list(data, offset, @max_records, &feature/3)

  defp tagged_list(data, offset, cap, decoder) do
    with <<count::16>> <- SFNT.slice(data, offset, 2),
         true <- count <= cap,
         records when is_binary(records) <- SFNT.slice(data, offset + 2, count * 6) do
      entries = for <<tag::binary-4, relative::16 <- records>>, do: {tag, relative}

      decode_tags(entries, data, offset, 2 + count * 6, decoder)
    else
      _ -> {[], false}
    end
  end

  defp decode_tags(entries, data, offset, minimum, decoder) do
    Enum.map_reduce(entries, true, fn {tag, relative}, valid ->
      tag = safe_tag(tag)

      {value, good} =
        if relative >= minimum,
          do: decoder.(data, offset + relative, tag),
          else: {%{tag: tag}, false}

      {value, valid and good}
    end)
  end

  defp safe_tag(nil), do: nil
  defp safe_tag(tag), do: SFNT.tag(tag)

  defp script(data, offset, tag) do
    with <<default::16, count::16>> <- SFNT.slice(data, offset, 4),
         true <- count <= @max_languages,
         records when is_binary(records) <- SFNT.slice(data, offset + 4, count * 6) do
      entries = for <<name::binary-4, relative::16 <- records>>, do: {name, relative}
      entries = if default == 0, do: entries, else: [{nil, default} | entries]

      {langs, valid} = decode_tags(entries, data, offset, 4 + count * 6, &lang/3)

      {%{
         tag: tag,
         languages: langs,
         language_count: count,
         default_language_present: default != 0
       }, valid}
    else
      _ -> {%{tag: tag}, false}
    end
  end

  defp lang(data, offset, tag) do
    with <<_order::16, required::16, count::16>> <- SFNT.slice(data, offset, 6),
         true <- count <= @max_records,
         list when is_binary(list) <- SFNT.slice(data, offset + 6, count * 2) do
      {%{
         tag: tag,
         required_feature_index: if(required == 0xFFFF, do: nil, else: required),
         feature_count: count
       }, true}
    else
      _ -> {%{tag: tag}, false}
    end
  end

  defp feature(data, offset, tag) do
    with <<params::16, count::16>> <- SFNT.slice(data, offset, 4),
         true <- count <= @max_records,
         list when is_binary(list) <- SFNT.slice(data, offset + 4, count * 2) do
      {%{tag: tag, parameters_present: params != 0, lookup_count: count}, true}
    else
      _ -> {%{tag: tag}, false}
    end
  end

  defp lookups(data, offset) do
    with <<count::16>> <- SFNT.slice(data, offset, 2),
         true <- count <= @max_records,
         records when is_binary(records) <- SFNT.slice(data, offset + 2, count * 2) do
      offsets = for <<n::16 <- records>>, do: n

      decode_lookups(offsets, data, offset, 2 + count * 2)
    else
      _ -> {[], false}
    end
  end

  defp decode_lookups(offsets, data, offset, minimum) do
    Enum.with_index(offsets)
    |> Enum.map_reduce(true, fn {relative, index}, valid ->
      {value, good} =
        if relative >= minimum,
          do: lookup(data, offset + relative, index),
          else: {%{index: index}, false}

      {value, valid and good}
    end)
  end

  defp lookup(data, offset, index) do
    with <<type::16, flags::16, count::16>> <- SFNT.slice(data, offset, 6),
         true <- count <= @max_records,
         records when is_binary(records) <- SFNT.slice(data, offset + 6, count * 2) do
      offsets = for <<n::16 <- records>>, do: n
      filter = if band(flags, 16) != 0, do: u16(data, offset + 6 + count * 2)
      header = 6 + count * 2 + if(band(flags, 16) != 0, do: 2, else: 0)

      valid =
        Enum.all?(offsets, &(&1 >= header and offset + &1 + 2 <= byte_size(data))) and
          (band(flags, 16) == 0 or is_integer(filter))

      {%{
         index: index,
         type: type,
         flags: flags,
         subtable_count: count,
         mark_filtering_set: filter
       }, valid}
    else
      _ -> {%{index: index}, false}
    end
  end

  defp gdef(
         <<1::16, minor::16, glyph_class::16, attach::16, caret::16, mark_class::16,
           rest::binary>> = data
       )
       when minor in [0, 2, 3] do
    mark_sets = if minor >= 2, do: u16(rest, 0), else: 0
    var = if minor == 3, do: u32(rest, 2), else: 0

    offsets = %{
      glyph_classes: glyph_class,
      attach_list: attach,
      ligature_carets: caret,
      mark_attachment_classes: mark_class,
      mark_glyph_sets: mark_sets,
      item_variation_store: var
    }

    valid =
      Enum.all?(Map.values(offsets), &(is_integer(&1) and (&1 == 0 or &1 + 2 <= byte_size(data))))

    glyphs = class_def(data, glyph_class)
    marks = class_def(data, mark_class)
    valid = valid and valid_class?(glyph_class, glyphs) and valid_class?(mark_class, marks)

    {%{
       version: {1, minor},
       descriptor_offsets: offsets,
       glyph_classes: glyphs,
       mark_attachment_classes: marks
     }, if(valid, do: nil, else: :invalid_sfnt_gdef)}
  end

  defp gdef(_), do: {%{}, :invalid_sfnt_gdef}

  defp valid_class?(0, _), do: true
  defp valid_class?(_, classes), do: is_map(classes)

  defp class_def(_, 0), do: nil

  defp class_def(data, offset) do
    case SFNT.slice(data, offset, min(6, max(byte_size(data) - offset, 0))) do
      <<1::16, _::16, count::16>> when offset + 6 + count * 2 <= byte_size(data) ->
        %{format: 1, glyph_count: count}

      <<2::16, count::16, _::binary>> when offset + 4 + count * 6 <= byte_size(data) ->
        %{format: 2, range_count: count}

      _ ->
        nil
    end
  end

  defp kern(<<0::16, count::16, rest::binary>>) when count <= @max_records do
    {items, valid} = kern_tables(rest, count, 0, [])

    {%{version: 0, subtable_count: count, subtables: items},
     if(valid and Enum.all?(items, &(&1.format != 0 or is_integer(&1.pair_count))),
       do: nil,
       else: :invalid_sfnt_kern
     )}
  end

  defp kern(<<0x00010000::32, count::32, rest::binary>>) when count <= @max_records do
    {items, valid} = kern_tables(rest, count, 1, [])

    {%{version: 1, subtable_count: count, subtables: items},
     if(valid and Enum.all?(items, &(&1.format != 0 or is_integer(&1.pair_count))),
       do: nil,
       else: :invalid_sfnt_kern
     )}
  end

  defp kern(_), do: {%{}, :invalid_sfnt_kern}

  defp kern_tables(_, 0, _, acc), do: {Enum.reverse(acc), true}

  defp kern_tables(<<ver::16, len::16, coverage::16, rest::binary>>, n, 0, acc)
       when len >= 6 and len - 6 <= byte_size(rest) do
    size = len - 6
    <<body::binary-size(size), tail::binary>> = rest
    format = coverage >>> 8

    item = %{
      version: ver,
      format: format,
      length: len,
      horizontal: band(coverage, 1) != 0,
      minimum: band(coverage, 2) != 0,
      cross_stream: band(coverage, 4) != 0,
      override: band(coverage, 8) != 0,
      pair_count: kern_pairs(body, format)
    }

    kern_tables(tail, n - 1, 0, [item | acc])
  end

  defp kern_tables(<<len::32, coverage, format, tuple::16, rest::binary>>, n, 1, acc)
       when len >= 8 and len - 8 <= byte_size(rest) do
    size = len - 8
    <<body::binary-size(size), tail::binary>> = rest

    item = %{
      format: format,
      length: len,
      vertical: band(coverage, 128) != 0,
      cross_stream: band(coverage, 64) != 0,
      variation: band(coverage, 32) != 0,
      tuple_index: tuple,
      pair_count: kern_pairs(body, format)
    }

    kern_tables(tail, n - 1, 1, [item | acc])
  end

  defp kern_tables(_, _, _, acc), do: {Enum.reverse(acc), false}

  defp kern_pairs(<<count::16, _::binary-6, rest::binary>>, 0) when count * 6 <= byte_size(rest),
    do: count

  defp kern_pairs(_, _), do: nil

  defp u16(data, offset) do
    case SFNT.slice(data, offset, 2) do
      <<n::16>> -> n
      _ -> nil
    end
  end

  defp u32(data, offset) do
    case SFNT.slice(data, offset, 4) do
      <<n::32>> -> n
      _ -> nil
    end
  end
end
