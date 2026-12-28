defmodule FormatParser.Document.DOCTables do
  @moduledoc """
  Selected MS-DOC table-stream structure descriptors: DOP base, explicit
  section properties, font/style/list headers and PLC record counts.
  Never follows body text pieces, field instructions, drawing or object data.
  """
  import Bitwise
  alias FormatParser.Document.CFB
  @max_sections 1024
  @sprms %{
    0x3006 => {:unprotected, :byte},
    0x3009 => {:break_type, :byte},
    0x300A => {:title_page, :byte},
    0x500B => {:columns, :columns},
    0x900C => {:column_spacing, :twips},
    0x300E => {:page_number_format, :byte},
    0xB017 => {:header_distance, :twips},
    0xB018 => {:footer_distance, :twips},
    0x301A => {:vertical_alignment, :byte},
    0x301D => {:orientation, :byte},
    0xB01F => {:page_width, :twips},
    0xB020 => {:page_height, :twips},
    0xB021 => {:left_margin, :twips},
    0xB022 => {:right_margin, :twips},
    0x9023 => {:top_margin, :signed_twips},
    0x9024 => {:bottom_margin, :signed_twips},
    0xB025 => {:gutter, :twips},
    0x3228 => {:right_to_left, :byte},
    0x501C => {:page_number_start, :unsigned}
  }
  @plc_sizes %{
    footnote_refs: 2,
    endnote_refs: 2,
    header_ranges: 0,
    character_format_pages: 4,
    paragraph_format_pages: 4,
    main_field_markers: 2,
    header_field_markers: 2,
    footnote_field_markers: 2,
    comment_field_markers: 2,
    endnote_field_markers: 2,
    textbox_field_markers: 2,
    header_textbox_field_markers: 2,
    bookmark_starts: 4
  }

  @doc "Reads selected table ranges and section property descriptors."
  @spec read(map(), map(), map(), map()) :: {map(), list()}
  def read(word, table, fib, pairs) do
    {ranges, invalid} = validate_ranges(table, pairs)
    {dop, dw} = dop(table, ranges[:document_properties])
    {sections, sw} = sections(word, table, ranges[:sections], fib.meaningful_bytes)
    {counts, cw} = counts(table, ranges)

    {%{
       table_ranges: ranges,
       document_properties: dop,
       section_count: sections.count,
       sections: sections.items,
       structure_counts: counts
     }, Enum.uniq(invalid ++ dw ++ sw ++ cw)}
  end

  defp validate_ranges(table, pairs) do
    Enum.reduce(pairs, {%{}, []}, fn {name, %{offset: offset, size: size} = pair},
                                     {acc, warnings} ->
      cond do
        size == 0 -> {acc, warnings}
        offset + size <= table.item.size -> {Map.put(acc, name, pair), warnings}
        true -> {acc, [{name, :invalid_word_table_range} | warnings]}
      end
    end)
  end

  defp dop(_, nil), do: {%{}, []}

  defp dop(table, %{offset: offset, size: size}) when size >= 84 do
    case CFB.read(table, offset, 84) do
      <<data::binary-84>> -> {dop_base(data), []}
      _ -> {%{}, [:truncated_word_dop]}
    end
  end

  defp dop(_, _), do: {%{}, [:truncated_word_dop]}

  defp dop_base(
         <<flags::little-64, _compat::little-16, tab::little-16, cp::little-16, hot::little-16,
           hyph::little-16, _::16, created::little-32, revised::little-32, printed::little-32,
           revision::little-signed-16, edited::little-signed-32, words::little-signed-32,
           chars::little-signed-32, pages::little-signed-16, paragraphs::little-signed-32,
           _endnote::16, statsflags::little-16, lines::little-signed-32, sw::little-signed-32,
           sc::little-signed-32, sp::little-signed-16, spa::little-signed-32,
           sl::little-signed-32, _password_hash::32, view::little-16>>
       ) do
    %{
      settings: %{
        facing_pages: bit(flags, 0),
        mail_merge_main: bit(flags, 2),
        automatic_hyphenation: bit(flags, 44),
        revision_tracking: bit(flags, 47),
        mirror_margins: bit(flags, 53),
        form_protection: bit(flags, 57),
        comments_locked: bit(flags, 52),
        revision_lock: bit(flags, 62),
        vba_project_locked: bit(flags, 61),
        embed_fonts: bit(flags, 63),
        default_tab: geometry(tab),
        web_codepage: cp,
        hyphenation_zone: geometry(hot),
        consecutive_hyphen_limit: hyph,
        saved_view: band(view, 7),
        saved_zoom_percent: band(view >>> 3, 0x1FF)
      },
      statistics: %{
        revision: revision,
        editing_minutes: edited,
        words: words,
        characters: chars,
        pages: pages,
        paragraphs: paragraphs,
        lines: lines,
        exact_counts: bit(flags, 49),
        includes_subdocuments: bit(statsflags, 15),
        words_with_subdocuments: sw,
        characters_with_subdocuments: sc,
        pages_with_subdocuments: sp,
        paragraphs_with_subdocuments: spa,
        lines_with_subdocuments: sl
      },
      dates: %{created: dttm(created), revised: dttm(revised), last_printed: dttm(printed)}
    }
  end

  defp bit(n, p), do: band(n, 1 <<< p) != 0
  defp geometry(n), do: %{twips: n, points: n / 20}

  defp dttm(0), do: nil

  defp dttm(n) do
    year = band(n >>> 20, 0x1FF) + 1900
    month = band(n >>> 16, 15)
    day = band(n >>> 11, 31)
    hour = band(n >>> 6, 31)
    minute = band(n, 63)

    with {:ok, date} <- Date.new(year, month, day),
         {:ok, time} <- Time.new(hour, minute, 0),
         do: NaiveDateTime.new!(date, time),
         else: (_ -> nil)
  end

  defp sections(_, _, nil, _), do: {%{count: 0, items: []}, []}

  defp sections(word, table, %{offset: offset, size: size}, meaningful)
       when size >= 4 and rem(size - 4, 16) == 0 do
    count = div(size - 4, 16)

    if count <= @max_sections do
      section_data(word, CFB.read(table, offset, size), count, meaningful)
    else
      {%{count: count, items: []}, [:word_section_limit]}
    end
  end

  defp sections(_, _, _, _), do: {%{count: 0, items: []}, [:invalid_word_sections]}

  defp section_data(word, data, count, meaningful) when is_binary(data) do
    cp_size = (count + 1) * 4
    <<positions::binary-size(cp_size), seds::binary>> = data
    cps = for <<n::little-signed-32 <- positions>>, do: n
    records = for <<_::16, pos::little-signed-32, _::binary-6 <- seds>>, do: pos

    if cps == Enum.sort(cps) and List.first(cps) >= 0 do
      starts = Enum.zip(cps, Enum.drop(cps, 1))

      {items, warnings} =
        Enum.zip(starts, records)
        |> Enum.with_index(1)
        |> Enum.map_reduce([], fn {{{first, last}, pos}, index}, ws ->
          {attributes, warning} = sepx(word, pos, meaningful)

          {%{index: index, first_cp: first, last_cp: last, attributes: attributes},
           if(warning, do: [warning | ws], else: ws)}
        end)

      {%{count: count, items: items}, warnings}
    else
      {%{count: count, items: []}, [:invalid_word_sections]}
    end
  end

  defp section_data(_, _, count, _), do: {%{count: count, items: []}, [:truncated_word_sections]}

  defp sepx(_, -1, _), do: {%{}, nil}

  defp sepx(word, offset, meaningful) when offset >= 0 and offset + 2 <= meaningful do
    with <<n::little-signed-16>> <- CFB.read(word, offset, 2),
         true <- n in 0..8192 and offset + 2 + n <= meaningful,
         data when is_binary(data) <- CFB.read(word, offset + 2, n) do
      prls(data, %{})
    else
      _ -> {%{}, :invalid_word_section_properties}
    end
  end

  defp sepx(_, _, _), do: {%{}, :invalid_word_section_properties}

  defp prls(<<>>, acc), do: {acc, nil}

  defp prls(<<op::little-16, rest::binary>>, acc) when band(op >>> 10, 7) == 4 do
    case operand(rest, band(op >>> 13, 7)) do
      {data, remaining} -> prls(remaining, record(acc, @sprms[op], data))
      _ -> {acc, :invalid_word_section_properties}
    end
  end

  defp prls(_, acc), do: {acc, :invalid_word_section_properties}

  defp operand(<<n, rest::binary>>, 6), do: take(rest, n)
  defp operand(_, 6), do: nil
  defp operand(rest, spra), do: take(rest, elem({1, 1, 2, 4, 2, 2, 0, 3}, spra))
  defp take(rest, n) when n <= byte_size(rest), do: :erlang.split_binary(rest, n)
  defp take(_, _), do: nil

  defp record(acc, {key, :byte}, <<n>>), do: Map.put(acc, key, n)
  defp record(acc, {key, :columns}, <<n::little-16>>), do: Map.put(acc, key, n + 1)
  defp record(acc, {key, :unsigned}, <<n::little-16>>), do: Map.put(acc, key, n)
  defp record(acc, {key, :twips}, <<n::little-16>>), do: Map.put(acc, key, geometry(n))

  defp record(acc, {key, :signed_twips}, <<n::little-signed-16>>),
    do: Map.put(acc, key, geometry(n))

  defp record(acc, _, _), do: acc

  defp counts(table, ranges) do
    {values, warnings} =
      Enum.reduce(@plc_sizes, {%{}, []}, fn {name, width}, {acc, ws} ->
        case ranges[name] do
          nil ->
            {acc, ws}

          %{size: size} when size >= 4 and rem(size - 4, width + 4) == 0 ->
            {Map.put(acc, name, div(size - 4, width + 4)), ws}

          _ ->
            {acc, [{name, :invalid_word_plc_length} | ws]}
        end
      end)

    Enum.reduce([:fonts, :styles, :list_table, :list_overrides], {values, warnings}, fn name,
                                                                                        acc ->
      count_header(acc, table, name, ranges[name])
    end)
  end

  defp count_header(acc, _, _, nil), do: acc

  defp count_header({acc, ws}, table, name, range) do
    case table_count(table, name, range) do
      n when is_integer(n) -> {Map.put(acc, name, n), ws}
      _ -> {acc, [{name, :invalid_word_table_header} | ws]}
    end
  end

  defp table_count(table, :styles, %{offset: offset, size: size}) when size >= 4 do
    case CFB.read(table, offset, 4) do
      <<header_size::little-16, count::little-16>>
      when header_size >= 2 and header_size + 2 <= size ->
        count

      _ ->
        nil
    end
  end

  defp table_count(table, :list_overrides, %{offset: offset, size: size}) when size >= 4 do
    case CFB.read(table, offset, 4) do
      <<n::little-32>> -> n
      _ -> nil
    end
  end

  defp table_count(table, name, %{offset: offset, size: size})
       when name in [:fonts, :list_table] and size >= 2 do
    case CFB.read(table, offset, 2) do
      <<n::little-16>> -> n
      _ -> nil
    end
  end

  defp table_count(_, _, _), do: nil
end
