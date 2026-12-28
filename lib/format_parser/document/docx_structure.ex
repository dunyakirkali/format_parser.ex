defmodule FormatParser.Document.DOCXStructure do
  @moduledoc """
  WordprocessingML structural summaries, without retaining paragraph text,
  field instructions, annotation contents or embedded object payloads.
  """
  alias FormatParser.Document.OPC

  @word [
    "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
    "http://purl.oclc.org/ooxml/wordprocessingml/main"
  ]
  @rel [
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships",
    "http://purl.oclc.org/ooxml/officeDocument/relationships"
  ]
  @count_fields %{
    "p" => :paragraphs,
    "r" => :runs,
    "tbl" => :tables,
    "tr" => :table_rows,
    "tc" => :table_cells,
    "drawing" => :drawings,
    "pict" => :legacy_pictures,
    "object" => :embedded_objects,
    "hyperlink" => :hyperlinks,
    "bookmarkStart" => :bookmarks,
    "ins" => :insertions,
    "del" => :deletions,
    "moveFrom" => :move_from,
    "moveTo" => :move_to,
    "sdt" => :content_controls,
    "fldSimple" => :simple_fields,
    "fldChar" => :field_characters,
    "commentRangeStart" => :comment_ranges,
    "commentReference" => :comment_references,
    "footnoteReference" => :footnote_references,
    "endnoteReference" => :endnote_references,
    "lastRenderedPageBreak" => :rendered_page_breaks,
    "altChunk" => :alternate_chunks
  }
  @setting_names [
    "trackRevisions",
    "doNotTrackMoves",
    "doNotTrackFormatting",
    "evenAndOddHeaders",
    "mirrorMargins",
    "gutterAtTop",
    "defaultTabStop",
    "characterSpacingControl",
    "savePreviewPicture",
    "updateFields",
    "embedTrueTypeFonts",
    "embedSystemFonts",
    "removePersonalInformation",
    "removeDateAndTime",
    "doNotEmbedSmartTags",
    "proofState",
    "zoom",
    "view",
    "documentProtection",
    "writeProtection"
  ]
  @section_fields [
    "pgSz",
    "pgMar",
    "cols",
    "docGrid",
    "type",
    "titlePg",
    "pgNumType",
    "vAlign",
    "textDirection",
    "bidi",
    "rtlGutter",
    "lnNumType",
    "footnotePr",
    "endnotePr"
  ]

  @doc "Reads main document geometry and counts, linked settings and descriptor parts."
  @spec read(map(), binary(), list()) :: {map(), map()}
  def read(zip, main, relations) do
    initial = %{
      counts: %{},
      sections: [],
      current_section: nil,
      styles: %{},
      numbering: %{},
      languages: %{},
      explicit_page_breaks: 0,
      root_namespace: nil
    }

    {body, zip} = OPC.xml(zip, main, initial, &document/2)
    {settings, zip} = related_read(zip, relations, "settings", %{}, &settings/2)
    {styles, zip} = related_read(zip, relations, "styles", %{types: %{}, count: 0}, &styles/2)
    {numbering, zip} = related_read(zip, relations, "numbering", %{}, &numbering/2)
    {fonts, zip} = related_read(zip, relations, "fontTable", [], &fonts/2)
    {notes, zip} = note_parts(zip, relations)
    result = body |> Map.delete(:current_section) |> Map.update!(:sections, &Enum.reverse/1)

    {Map.merge(result, %{
       settings: settings,
       style_definitions: styles,
       numbering_definitions: numbering,
       font_names: Enum.reverse(fonts),
       related_story_counts: notes
     }), zip}
  end

  defp related_read(zip, rels, type, initial, reducer) do
    case OPC.related(rels, type) do
      nil -> {initial, zip}
      part -> OPC.xml(zip, part, initial, reducer)
    end
  end

  defp document({:start, [{"document", ns}], _}, acc) when ns in @word,
    do: %{acc | root_namespace: ns}

  defp document({:start, [{"sectPr", ns} | _], _}, acc) when ns in @word,
    do: %{acc | current_section: %{}}

  defp document({:end, [{"sectPr", ns} | _]}, %{current_section: section} = acc)
       when ns in @word and is_map(section) do
    %{
      acc
      | current_section: nil,
        sections: if(length(acc.sections) < 512, do: [section | acc.sections], else: acc.sections)
    }
  end

  defp document(
         {:start, [{name, ns}, {"sectPr", ns} | _], attrs},
         %{current_section: section} = acc
       )
       when ns in @word and is_map(section),
       do: %{acc | current_section: section_field(section, name, ns, attrs)}

  defp document({:start, [{name, ns} | _], attrs}, acc) when ns in @word do
    acc = count(acc, @count_fields[name])
    document_field(acc, name, ns, attrs)
  end

  defp document(_, acc), do: acc

  defp count(acc, nil), do: acc
  defp count(acc, key), do: Map.update!(acc, :counts, &Map.update(&1, key, 1, fn n -> n + 1 end))

  defp document_field(acc, "br", ns, attrs) do
    if attrs[{"type", ns}] == "page",
      do: Map.update!(acc, :explicit_page_breaks, &(&1 + 1)),
      else: acc
  end

  defp document_field(acc, name, ns, attrs) when name in ["pStyle", "rStyle", "tblStyle"],
    do: Map.update!(acc, :styles, &histogram(&1, attrs[{"val", ns}]))

  defp document_field(acc, "numId", ns, attrs),
    do: Map.update!(acc, :numbering, &histogram(&1, attrs[{"val", ns}]))

  defp document_field(acc, "lang", ns, attrs),
    do: Map.update!(acc, :languages, &histogram(&1, attrs[{"val", ns}]))

  defp document_field(acc, _, _, _), do: acc

  defp histogram(map, key) when is_binary(key) and byte_size(key) <= 512 do
    if map_size(map) < 2048 or Map.has_key?(map, key),
      do: Map.update(map, key, 1, &(&1 + 1)),
      else: map
  end

  defp histogram(map, _), do: map

  defp section_field(section, name, ns, attrs) when name in @section_fields,
    do: Map.put(section, name, word_attributes(attrs, ns))

  defp section_field(section, name, ns, attrs)
       when name in ["headerReference", "footerReference"] do
    ref = %{type: attrs[{"type", ns}], id: Enum.find_value(@rel, &attrs[{"id", &1}])}
    Map.update(section, name, [ref], fn list -> Enum.take(list ++ [ref], 64) end)
  end

  defp section_field(section, _, _, _), do: section

  defp word_attributes(attrs, ns),
    do:
      Map.new(Enum.filter(attrs, fn {{_, uri}, _} -> uri == ns end), fn {{name, _}, v} ->
        {name, v}
      end)

  defp settings({:start, [{name, ns}, {"settings", ns}], attrs}, acc)
       when ns in @word and name in @setting_names do
    # Retain protection type/flags, not salt, hash or other credential values.
    values = word_attributes(attrs, ns)

    values =
      if name in ["documentProtection", "writeProtection"],
        do: Map.take(values, ["edit", "enforcement", "formatting", "recommended"]),
        else: values

    Map.put(acc, name, values)
  end

  defp settings(_, acc), do: acc

  defp styles({:start, [{"style", ns}, {"styles", ns}], attrs}, acc) when ns in @word,
    do: %{acc | count: acc.count + 1, types: histogram(acc.types, attrs[{"type", ns}])}

  defp styles(_, acc), do: acc

  defp numbering({:start, [{name, ns}, {"numbering", ns}], _}, acc)
       when ns in @word and name in ["num", "abstractNum", "numPicBullet"],
       do: Map.update(acc, name, 1, &(&1 + 1))

  defp numbering(_, acc), do: acc

  defp fonts({:start, [{"font", ns}, {"fonts", ns}], attrs}, acc)
       when ns in @word and length(acc) < 512 do
    case attrs[{"name", ns}] do
      name when is_binary(name) and byte_size(name) <= 512 -> [name | acc]
      _ -> acc
    end
  end

  defp fonts(_, acc), do: acc

  defp note_parts(zip, relations) do
    Enum.reduce(["comments", "footnotes", "endnotes", "header", "footer"], {%{}, zip}, fn type,
                                                                                          {acc,
                                                                                           state} ->
      parts =
        relations
        |> Enum.filter(&(&1.present and OPC.relationship_type?(&1.type, type)))
        |> Enum.take(128)

      {counts, state} =
        Enum.map_reduce(parts, state, fn rel, s ->
          {count, s} = OPC.xml(s, rel.part, %{}, &story/2)
          {%{part: rel.part, counts: count}, s}
        end)

      {Map.put(acc, type, counts), state}
    end)
  end

  defp story({:start, [{name, ns} | _], _}, acc)
       when ns in @word and name in ["comment", "footnote", "endnote", "p", "tbl", "drawing"],
       do: Map.update(acc, name, 1, &(&1 + 1))

  defp story(_, acc), do: acc
end
