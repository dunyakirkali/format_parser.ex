defmodule FormatParser.Font.SFNTCmap do
  @moduledoc """
  SFNT cmap encoding and coverage metadata. Computes on ranges and encoded
  glyph-index arrays; does not expand direct Unicode ranges into individual
  codepoints or expose glyph-index mappings.
  """
  import Bitwise
  alias FormatParser.Font.SFNT
  @max_encodings 128
  @max_groups 8192
  @max_ranges 8192
  @total_ranges 32_768
  @byte_budget 8 * 1024 * 1024
  @max_array 262_144

  @doc "Reads cmap encodings and bounded Unicode/non-Unicode coverage intervals."
  @spec parse(binary() | nil, non_neg_integer() | nil) :: {map(), list()}
  def parse(<<0::16, count::16, rest::binary>> = data, glyphs)
      when count <= @max_encodings and count * 8 <= byte_size(rest) do
    <<records::binary-size(count * 8), _::binary>> = rest

    entries =
      for <<p::16, e::16, offset::32 <- records>>,
        do: %{platform_id: p, encoding_id: e, offset: offset, unicode: unicode?(p, e)}

    offsets = entries |> Enum.map(& &1.offset) |> Enum.uniq()

    {tables, {_, _, warnings}} =
      Enum.map_reduce(
        offsets,
        {@byte_budget, @total_ranges, []},
        &subtable(data, glyphs, count, &1, &2)
      )

    unicode_offsets =
      entries |> Enum.filter(& &1.unicode) |> Enum.map(& &1.offset) |> Map.new(&{&1, true})

    coverage =
      Enum.filter(tables, &(Map.has_key?(unicode_offsets, &1.offset) and &1.format != 14))

    ranges = coverage |> Enum.flat_map(& &1.ranges) |> unicode_ranges() |> merge()

    complete =
      coverage != [] and Enum.all?(coverage, & &1.coverage_complete) and
        length(ranges) <= @max_ranges

    value = %{
      version: 0,
      encoding_count: count,
      encodings: entries,
      subtables: tables,
      unicode_ranges: Enum.take(ranges, @max_ranges),
      unicode_codepoint_count: range_count(ranges),
      coverage_complete: complete
    }

    {value,
     Enum.uniq(
       if(length(ranges) > @max_ranges, do: [:sfnt_cmap_range_limit | warnings], else: warnings)
     )}
  end

  def parse(nil, _), do: {%{}, [:missing_sfnt_cmap]}
  def parse(_, _), do: {%{}, [:invalid_sfnt_cmap]}

  defp unicode?(0, _), do: true
  defp unicode?(3, e) when e in [1, 10], do: true
  defp unicode?(_, _), do: false

  defp subtable(data, glyphs, count, offset, {bytes, ranges, warnings}) do
    with true <- offset >= 4 + count * 8,
         <<fmt::16>> <- SFNT.slice(data, offset, 2),
         {length, language} <- subheader(data, offset, fmt),
         true <- length > 0 and length <= bytes,
         content when is_binary(content) <- SFNT.slice(data, offset, length) do
      {item, warning} = coverage(content, fmt, glyphs)
      result = merge(item.ranges)
      limit = min(@max_ranges, ranges)
      complete = item.coverage_complete and length(result) <= limit
      stored = Enum.take(result, limit)
      ws = if length(result) > limit, do: [:sfnt_cmap_range_limit | warnings], else: warnings
      ws = if warning, do: [warning | ws], else: ws

      descriptor =
        Map.merge(item, %{
          offset: offset,
          format: fmt,
          length: length,
          language_id: language,
          ranges: stored,
          mapped_code_count: range_count(result),
          coverage_complete: complete
        })

      {descriptor, {bytes - length, ranges - length(stored), ws}}
    else
      _ ->
        {%{
           offset: offset,
           format: nil,
           ranges: [],
           coverage_complete: false,
           mapped_code_count: 0
         }, {bytes, ranges, [:invalid_or_limited_sfnt_cmap_subtable | warnings]}}
    end
  end

  defp subheader(data, offset, fmt) when fmt in [0, 2, 4, 6] do
    case SFNT.slice(data, offset, 6) do
      <<_::16, n::16, l::16>> -> {n, l}
      _ -> nil
    end
  end

  defp subheader(data, offset, fmt) when fmt in [8, 10, 12, 13] do
    case SFNT.slice(data, offset, 12) do
      <<_::32, n::32, l::32>> -> {n, l}
      _ -> nil
    end
  end

  defp subheader(data, offset, 14) do
    case SFNT.slice(data, offset, 6) do
      <<_::16, n::32>> -> {n, nil}
      _ -> nil
    end
  end

  defp subheader(_, _, _), do: nil

  defp coverage(<<0::16, _::32, array::binary-256, _::binary>>, 0, glyphs),
    do: {result(array_ranges(array, 0, glyphs, 8, 0)), nil}

  defp coverage(<<6::16, _::32, first::16, n::16, rest::binary>>, 6, glyphs)
       when byte_size(rest) >= n * 2 and first + n <= 65_536,
       do: {result(array_ranges(binary_part(rest, 0, n * 2), first, glyphs, 16, 0)), nil}

  defp coverage(<<10::16, _::binary-10, first::32, n::32, rest::binary>>, 10, glyphs)
       when n <= @max_array and byte_size(rest) >= n * 2 and first + n <= 0x110000,
       do: {result(array_ranges(binary_part(rest, 0, n * 2), first, glyphs, 16, 0)), nil}

  defp coverage(data, 4, glyphs), do: format4(data, glyphs)
  defp coverage(data, fmt, glyphs) when fmt in [12, 13], do: groups(data, fmt, glyphs)
  defp coverage(data, 14, _), do: variations(data)

  defp coverage(_, fmt, _) when fmt in [2, 8],
    do: {%{ranges: [], coverage_complete: false}, :unsupported_sfnt_cmap_coverage}

  defp coverage(_, _, _), do: invalid()

  defp result(ranges), do: %{ranges: ranges, coverage_complete: true}
  defp invalid, do: {%{ranges: [], coverage_complete: false}, :invalid_sfnt_cmap_coverage}

  defp glyph_max(nil), do: 65_535
  defp glyph_max(n), do: max(n - 1, 0)

  defp array_ranges(data, first, glyphs, width, delta) do
    highest = glyph_max(glyphs)

    {ranges, open, _} =
      for(<<gid::size(width) <- data>>, do: gid)
      |> Enum.reduce({[], nil, first}, fn gid, {acc, open, cp} ->
        glyph = if gid == 0, do: 0, else: band(gid + delta, 0xFFFF)
        {acc, open} = add_code(acc, open, cp, glyph > 0 and glyph <= highest)
        {acc, open, cp + 1}
      end)

    Enum.reverse(if(open, do: [open | ranges], else: ranges))
  end

  defp add_code(acc, nil, cp, true), do: {acc, {cp, cp}}
  defp add_code(acc, {start, _}, cp, true), do: {acc, {start, cp}}
  defp add_code(acc, nil, _, false), do: {acc, nil}
  defp add_code(acc, open, _, false), do: {[open | acc], nil}

  defp format4(<<4::16, _::32, twice::16, _::binary-6, rest::binary>> = data, glyphs)
       when twice > 0 and rem(twice, 2) == 0 and twice <= @max_groups * 2 and
              byte_size(rest) >= twice * 4 + 2 do
    n = div(twice, 2)

    <<ends::binary-size(twice), _pad::16, starts::binary-size(twice), deltas::binary-size(twice),
      offsets::binary-size(twice), _::binary>> = rest

    segments =
      Enum.zip([words(starts), words(ends), words(deltas), words(offsets)]) |> Enum.with_index()

    ranges = Enum.map(segments, fn {{a, b, _, _}, _} -> {a, b} end)

    if ordered?(ranges, -1), do: format4_segments(data, segments, n, glyphs), else: invalid()
  end

  defp format4(_, _), do: invalid()

  defp format4_segments(data, segments, n, glyphs) do
    {ranges, valid} =
      Enum.reduce(segments, {[], true}, fn {seg, i}, {acc, valid} ->
        case segment(data, seg, i, n, glyphs) do
          list when is_list(list) -> {Enum.reverse(list, acc), valid}
          _ -> {acc, false}
        end
      end)

    sentinel =
      Enum.any?(segments, fn {seg, i} -> seg == {0xFFFF, 0xFFFF, 1, 0xFFFF} and i == n - 1 end)

    {%{ranges: ranges, coverage_complete: valid, segment_count: n},
     segment_warning(valid, sentinel)}
  end

  defp segment_warning(false, _), do: :invalid_sfnt_cmap_segment
  defp segment_warning(true, true), do: :nonconformant_sfnt_cmap_sentinel
  defp segment_warning(_, _), do: nil

  defp words(data), do: for(<<n::16 <- data>>, do: n)

  defp segment(_, {0xFFFF, 0xFFFF, 1, 0xFFFF}, i, n, _) when i == n - 1, do: []

  defp segment(_, {first, last, delta, 0}, _, _, glyphs) do
    count = last - first + 1
    start = band(first + delta, 0xFFFF)
    n = min(count, 65_536 - start)

    direct(first, n, start, glyph_max(glyphs)) ++
      direct(first + n, count - n, 0, glyph_max(glyphs))
  end

  defp segment(data, {first, last, delta, offset}, i, n, glyphs) do
    start = 16 + 6 * n + 2 * i + offset
    count = last - first + 1

    if rem(offset, 2) == 0 and start >= 16 + 8 * n do
      case SFNT.slice(data, start, count * 2) do
        values when is_binary(values) -> array_ranges(values, first, glyphs, 16, delta)
        _ -> nil
      end
    end
  end

  defp direct(first, count, start_glyph, highest) when count > 0 do
    lo = max(start_glyph, 1)
    hi = min(start_glyph + count - 1, highest)
    if lo <= hi, do: [{first + lo - start_glyph, first + hi - start_glyph}], else: []
  end

  defp direct(_, _, _, _), do: []

  defp groups(<<_::binary-12, n::32, rest::binary>>, fmt, glyphs)
       when n <= @max_groups and byte_size(rest) >= n * 12 do
    <<records::binary-size(n * 12), _::binary>> = rest
    records = for <<a::32, b::32, gid::32 <- records>>, do: {a, b, gid}
    ranges = Enum.map(records, fn {a, b, _} -> {a, b} end)
    highest = glyph_max(glyphs)

    if ordered?(ranges, -1) and Enum.all?(ranges, fn {_, b} -> b <= 0x10FFFF end) do
      mapped = Enum.flat_map(records, &group(&1, fmt, highest))
      {%{ranges: mapped, coverage_complete: true, group_count: n}, nil}
    else
      invalid()
    end
  end

  defp groups(_, _, _), do: invalid()

  defp group({a, b, gid}, 12, highest), do: direct(a, b - a + 1, gid, highest)
  defp group({a, b, gid}, 13, highest), do: if(gid > 0 and gid <= highest, do: [{a, b}], else: [])

  defp ordered?([], _), do: true
  defp ordered?([{a, b} | tail], last) when a > last and a <= b, do: ordered?(tail, b)
  defp ordered?(_, _), do: false

  defp variations(<<14::16, _length::32, n::32, rest::binary>> = data)
       when n <= 256 and byte_size(rest) >= n * 11 do
    <<records::binary-size(n * 11), _::binary>> = rest

    selectors =
      for <<selector::24, default::32, nondefault::32 <- records>>,
        do: {selector, default, nondefault}

    {items, valid} = Enum.map_reduce(selectors, true, &selector(data, n, &1, &2))

    {%{
       ranges: [],
       coverage_complete: valid,
       variation_selector_count: n,
       variation_selectors: items
     }, if(valid, do: nil, else: :invalid_sfnt_variation_sequences)}
  end

  defp variations(_), do: invalid()

  defp selector(data, n, {selector, default, nondefault}, acc) do
    first = 10 + n * 11
    d = if default == 0 or default >= first, do: default_uvs(data, default)
    nd = if nondefault == 0 or nondefault >= first, do: other_uvs(data, nondefault)

    {%{selector: selector, default_code_count: d, nondefault_mapping_count: nd},
     acc and is_integer(d) and is_integer(nd) and valid_selector?(selector)}
  end

  defp valid_selector?(selector), do: selector in 0xFE00..0xFE0F or selector in 0xE0100..0xE01EF

  defp valid_unicode_ranges?(ranges),
    do: ordered?(ranges, -1) and Enum.all?(ranges, fn {_, b} -> b <= 0x10FFFF end)

  defp default_uvs(_, 0), do: 0

  defp default_uvs(data, offset) do
    with <<count::32>> <- SFNT.slice(data, offset, 4),
         true <- count <= @max_groups,
         records when is_binary(records) <- SFNT.slice(data, offset + 4, count * 4) do
      ranges = for <<a::24, n <- records>>, do: {a, a + n}

      if valid_unicode_ranges?(ranges), do: range_count(ranges)
    else
      _ -> nil
    end
  end

  defp other_uvs(_, 0), do: 0

  defp other_uvs(data, offset) do
    with <<count::32>> <- SFNT.slice(data, offset, 4),
         true <- count <= @max_groups,
         records when is_binary(records) <- SFNT.slice(data, offset + 4, count * 5) do
      entries = for <<cp::24, _gid::16 <- records>>, do: {cp, cp}
      if valid_unicode_ranges?(entries), do: count
    else
      _ -> nil
    end
  end

  defp unicode_ranges(ranges) do
    Enum.flat_map(ranges, fn {a, b} ->
      [{a, min(b, 0xD7FF)}, {max(a, 0xE000), min(b, 0x10FFFF)}]
      |> Enum.filter(fn {x, y} -> x <= y end)
    end)
  end

  defp merge(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      {a, b}, [{x, y} | tail] when a <= y + 1 -> [{x, max(y, b)} | tail]
      range, acc -> [range | acc]
    end)
    |> Enum.reverse()
  end

  defp range_count(ranges), do: Enum.reduce(ranges, 0, fn {a, b}, n -> n + b - a + 1 end)
end
