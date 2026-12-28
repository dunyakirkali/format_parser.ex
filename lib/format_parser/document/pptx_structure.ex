defmodule FormatParser.Document.PPTXStructure do
  @moduledoc """
  PresentationML main-part metadata and master, layout, theme and presentation
  property descriptors. Slide order is determined by the main slide ID list,
  not filenames. No text, media or embedded payloads are interpreted.
  """
  alias FormatParser.Document.{OPC, OPCZIP}

  @presentation [
    "http://schemas.openxmlformats.org/presentationml/2006/main",
    "http://purl.oclc.org/ooxml/presentationml/main"
  ]
  @drawing [
    "http://schemas.openxmlformats.org/drawingml/2006/main",
    "http://purl.oclc.org/ooxml/drawingml/main"
  ]
  @rel [
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships",
    "http://purl.oclc.org/ooxml/officeDocument/relationships"
  ]
  @section_ns "http://schemas.microsoft.com/office/powerpoint/2010/main"

  @doc "Reads presentation attributes, dimensions, ordered slides, master IDs and custom shows."
  @spec presentation(map(), binary(), list()) :: {map(), map()}
  def presentation(zip, path, rels) do
    initial = %{
      root_namespace: nil,
      attributes: %{},
      slide_size: nil,
      notes_size: nil,
      slide_count: 0,
      slides: [],
      masters: [],
      notes_masters: [],
      handout_masters: [],
      custom_shows: [],
      current_show: nil,
      sections: [],
      current_section: nil,
      protection_present: false
    }

    {value, zip} = OPC.xml(zip, path, initial, &presentation_event/2)
    slides = value.slides |> Enum.reverse() |> Enum.map(&slide_target(&1, rels))

    zip =
      if value.slide_count > length(slides), do: OPCZIP.warn(zip, {path, :slide_limit}), else: zip

    result = value |> Map.drop([:current_show, :current_section]) |> Map.put(:slides, slides)

    {reverse_lists(result, [:masters, :notes_masters, :handout_masters, :custom_shows, :sections]),
     zip}
  end

  defp presentation_event({:start, [{"presentation", ns}], attrs}, acc) when ns in @presentation,
    do: %{
      acc
      | root_namespace: ns,
        attributes:
          Map.take(
            plain(attrs),
            ~w(firstSlideNum showSpecialPlsOnTitleSld rtl removePersonalInfo compatMode strictFirstAndLastChars embedTrueTypeFonts saveSubsetFonts autoCompressPictures bookmarkIdSeed conformance)
          )
    }

  defp presentation_event({:start, [{"sldSz", ns}, {"presentation", ns}], attrs}, acc)
       when ns in @presentation,
       do: %{acc | slide_size: dimensions(attrs)}

  defp presentation_event({:start, [{"notesSz", ns}, {"presentation", ns}], attrs}, acc)
       when ns in @presentation,
       do: %{acc | notes_size: dimensions(attrs)}

  defp presentation_event(
         {:start, [{"sldId", ns}, {"sldIdLst", ns}, {"presentation", ns}], attrs},
         acc
       )
       when ns in @presentation do
    descriptor = %{
      id: integer(attrs[{"id", nil}]),
      relationship_id: relationship_id(attrs),
      index: acc.slide_count + 1
    }

    %{acc | slides: take(acc.slides, descriptor, 1024), slide_count: acc.slide_count + 1}
  end

  defp presentation_event({:start, [{name, ns}, {_, ns}, {"presentation", ns}], attrs}, acc)
       when ns in @presentation and name in ["sldMasterId", "notesMasterId", "handoutMasterId"] do
    key = master_key(name)
    descriptor = %{id: integer(attrs[{"id", nil}]), relationship_id: relationship_id(attrs)}
    Map.update!(acc, key, &take(&1, descriptor, 512))
  end

  defp presentation_event({:start, [{"modifyVerifier", ns}, {"presentation", ns}], _}, acc)
       when ns in @presentation,
       do: %{acc | protection_present: true}

  defp presentation_event({:start, [{"custShow", ns}, {"custShowLst", ns} | _], attrs}, acc)
       when ns in @presentation,
       do: %{
         acc
         | current_show: %{
             id: integer(attrs[{"id", nil}]),
             name: attrs[{"name", nil}],
             slide_relationship_ids: []
           }
       }

  defp presentation_event(
         {:start, [{"sld", ns}, {"sldLst", ns}, {"custShow", ns} | _], attrs},
         %{current_show: show} = acc
       )
       when ns in @presentation and is_map(show),
       do: %{
         acc
         | current_show:
             Map.update!(show, :slide_relationship_ids, &take(&1, relationship_id(attrs), 1024))
       }

  defp presentation_event({:end, [{"custShow", ns} | _]}, %{current_show: show} = acc)
       when ns in @presentation and is_map(show),
       do: %{
         acc
         | current_show: nil,
           custom_shows:
             take(acc.custom_shows, reverse_lists(show, [:slide_relationship_ids]), 256)
       }

  defp presentation_event(
         {:start, [{"section", @section_ns}, {"sectionLst", @section_ns} | _], attrs},
         acc
       ),
       do: %{
         acc
         | current_section: %{id: attrs[{"id", nil}], name: attrs[{"name", nil}], slide_ids: []}
       }

  defp presentation_event(
         {:start,
          [{"sldId", @section_ns}, {"sldIdLst", @section_ns}, {"section", @section_ns} | _],
          attrs},
         %{current_section: section} = acc
       )
       when is_map(section),
       do: %{
         acc
         | current_section:
             Map.update!(section, :slide_ids, &take(&1, integer(attrs[{"id", nil}]), 1024))
       }

  defp presentation_event(
         {:end, [{"section", @section_ns} | _]},
         %{current_section: section} = acc
       )
       when is_map(section),
       do: %{
         acc
         | current_section: nil,
           sections: take(acc.sections, reverse_lists(section, [:slide_ids]), 256)
       }

  defp presentation_event(_, acc), do: acc

  defp master_key("sldMasterId"), do: :masters
  defp master_key("notesMasterId"), do: :notes_masters
  defp master_key("handoutMasterId"), do: :handout_masters

  defp slide_target(slide, rels) do
    rel = Enum.find(rels, &(&1.id == slide.relationship_id))
    part = if rel && rel.present && OPC.relationship_type?(rel.type, "slide"), do: rel.part
    Map.merge(slide, %{part: part, relationship: rel})
  end

  defp dimensions(attrs) do
    x = integer(attrs[{"cx", nil}])
    y = integer(attrs[{"cy", nil}])

    %{
      width_emu: x,
      height_emu: y,
      width_points: units(x, 12_700),
      height_points: units(y, 12_700),
      width_inches: units(x, 914_400),
      height_inches: units(y, 914_400),
      type: attrs[{"type", nil}]
    }
  end

  defp units(n, divisor) when is_integer(n) and n > 0, do: n / divisor
  defp units(_, _), do: nil

  @doc "Reads presentation properties and bounded related master, layout and theme descriptors."
  @spec related_parts(map(), list()) :: {map(), map()}
  def related_parts(zip, rels) do
    Enum.reduce(
      [
        "slideMaster",
        "notesMaster",
        "handoutMaster",
        "presProps",
        "viewProps",
        "theme",
        "tableStyles"
      ],
      {%{}, zip},
      fn kind, {acc, state} ->
        candidates =
          Enum.filter(rels, &(&1.present and OPC.relationship_type?(&1.type, kind)))
          |> Enum.take(128)

        {parts, state} = Enum.map_reduce(candidates, state, &related/2)
        {Map.put(acc, kind, parts), state}
      end
    )
  end

  defp related(rel, zip) do
    {value, zip} = OPC.xml(zip, rel.part, initial(), &descriptor_event/2)
    {relationships, zip} = OPC.relationships(zip, rel.part)

    layouts =
      Enum.filter(relationships, &(&1.present and OPC.relationship_type?(&1.type, "slideLayout")))
      |> Enum.take(128)

    themes =
      Enum.filter(relationships, &(&1.present and OPC.relationship_type?(&1.type, "theme")))
      |> Enum.take(32)

    {layouts, zip} = Enum.map_reduce(layouts, zip, &linked/2)
    {themes, zip} = Enum.map_reduce(themes, zip, &linked/2)

    {Map.merge(value, %{
       part: rel.part,
       relationships: relationships,
       layouts: layouts,
       themes: themes
     }), zip}
  end

  defp linked(rel, zip) do
    {value, zip} = OPC.xml(zip, rel.part, initial(), &descriptor_event/2)
    {relationships, zip} = OPC.relationships(zip, rel.part)
    {Map.merge(value, %{part: rel.part, relationships: relationships}), zip}
  end

  defp initial,
    do: %{
      root: nil,
      attributes: %{},
      name: nil,
      counts: %{},
      placeholder_types: %{},
      settings: %{},
      theme: %{}
    }

  defp descriptor_event({:start, [{name, ns}], attrs}, acc) when ns in @presentation,
    do: %{
      acc
      | root: name,
        attributes:
          Map.take(
            plain(attrs),
            ~w(type matchingName preserve showMasterSp showMasterPhAnim userDrawn lastView showComments)
          )
    }

  defp descriptor_event({:start, [{"cSld", ns}, _], attrs}, acc) when ns in @presentation,
    do: %{acc | name: attrs[{"name", nil}]}

  defp descriptor_event({:start, [{"ph", ns} | _], attrs}, acc) when ns in @presentation,
    do: update_in(acc, [:placeholder_types], &histogram(&1, attrs[{"type", nil}] || "obj"))

  defp descriptor_event({:start, [{name, ns} | _], attrs}, acc) when ns in @presentation,
    do: presentation_descriptor(name, attrs, acc)

  defp descriptor_event({:start, [{name, ns}], attrs}, acc) when ns in @drawing,
    do: theme_descriptor(name, attrs, %{acc | root: name})

  defp descriptor_event({:start, [{name, ns} | _], attrs}, acc) when ns in @drawing,
    do: theme_descriptor(name, attrs, acc)

  defp descriptor_event(_, acc), do: acc

  defp presentation_descriptor(name, attrs, acc)
       when name in [
              "showPr",
              "present",
              "browse",
              "kiosk",
              "sldAll",
              "sldRg",
              "custShow",
              "normalViewPr",
              "slideViewPr",
              "outlineViewPr",
              "notesTextViewPr",
              "sorterViewPr",
              "gridSpacing",
              "cViewPr",
              "cSldViewPr"
            ],
       do: put_in(acc, [:settings, name], plain(attrs))

  defp presentation_descriptor(name, _, acc)
       when name in ["sp", "grpSp", "pic", "graphicFrame", "cxnSp", "sldLayoutId"],
       do: update_in(acc, [:counts, name], fn n -> (n || 0) + 1 end)

  defp presentation_descriptor(_, _, acc), do: acc

  defp theme_descriptor(name, attrs, acc)
       when name in ["theme", "clrScheme", "fontScheme", "fmtScheme"],
       do: put_in(acc, [:theme, name], attrs[{"name", nil}])

  defp theme_descriptor("tblStyle", _, acc),
    do: update_in(acc, [:counts, "tblStyle"], fn n -> (n || 0) + 1 end)

  defp theme_descriptor("latin", attrs, acc),
    do:
      update_in(acc, [:theme, "latin_fonts"], fn fonts ->
        take(fonts || [], attrs[{"typeface", nil}], 64)
      end)

  defp theme_descriptor(_, _, acc), do: acc

  @doc "Returns unqualified XML attributes as lexical strings."
  @spec plain(map()) :: map()
  def plain(attrs), do: Map.new(for {{name, nil}, value} <- attrs, do: {name, value})

  @doc "Resolves relationship ID qualified in Strict or Transitional namespace."
  @spec relationship_id(map()) :: binary() | nil
  def relationship_id(attrs), do: Enum.find_value(@rel, &attrs[{"id", &1}])

  @doc "Parses a bounded lexical integer."
  @spec integer(term()) :: integer() | nil
  def integer(value) when is_binary(value) and byte_size(value) <= 32 do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  def integer(_), do: nil

  @doc "Prepends values within the specified descriptor ceiling."
  @spec take(list(), term(), non_neg_integer()) :: list()
  def take(list, val, limit) when length(list) < limit, do: [val | list]
  def take(list, _, _), do: list

  @doc "Increments a bounded histogram of lexical metadata keys."
  @spec histogram(map(), term()) :: map()
  def histogram(map, key) when is_binary(key) and byte_size(key) <= 512 do
    if map_size(map) < 2048 or Map.has_key?(map, key),
      do: Map.update(map, key, 1, &(&1 + 1)),
      else: map
  end

  def histogram(map, _), do: map

  defp reverse_lists(value, keys),
    do: Enum.reduce(keys, value, &Map.update!(&2, &1, fn entries -> Enum.reverse(entries) end))
end
