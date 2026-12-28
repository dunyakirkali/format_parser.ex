defmodule FormatParser.Document.PPTXSlide do
  @moduledoc """
  Structural slide descriptors, transitions and animations, related notes,
  comments, layouts, media and charts. Does not read text contents, follow
  hyperlink actions, retrieve resources or render any shape.
  """
  alias FormatParser.Document.{OPC, OPCZIP, PPTXStructure}

  @presentation [
    "http://schemas.openxmlformats.org/presentationml/2006/main",
    "http://purl.oclc.org/ooxml/presentationml/main"
  ]
  @drawing [
    "http://schemas.openxmlformats.org/drawingml/2006/main",
    "http://purl.oclc.org/ooxml/drawingml/main"
  ]
  @chart [
    "http://schemas.openxmlformats.org/drawingml/2006/chart",
    "http://purl.oclc.org/ooxml/drawingml/chart"
  ]
  @p14 "http://schemas.microsoft.com/office/powerpoint/2010/main"
  @counts %{
    "sp" => :shapes,
    "pic" => :pictures,
    "grpSp" => :groups,
    "graphicFrame" => :graphic_frames,
    "cxnSp" => :connectors,
    "contentPart" => :content_parts,
    "oleObj" => :embedded_objects,
    "control" => :controls,
    "audio" => :audio_nodes,
    "video" => :video_nodes,
    "media" => :media_nodes,
    "timing" => :timing_nodes,
    "transition" => :transition_nodes,
    "anim" => :animations,
    "animClr" => :color_animations,
    "animEffect" => :effect_animations,
    "animMotion" => :motion_animations,
    "animRot" => :rotation_animations,
    "animScale" => :scale_animations,
    "set" => :set_animations,
    "cmd" => :command_nodes,
    "cTn" => :time_nodes,
    "par" => :parallel_nodes,
    "seq" => :sequence_nodes,
    "cm" => :comments
  }
  @drawing_counts %{
    "p" => :text_paragraphs,
    "r" => :text_runs,
    "fld" => :text_fields,
    "tbl" => :tables,
    "tr" => :table_rows,
    "tc" => :table_cells,
    "hlinkClick" => :hyperlink_clicks,
    "hlinkHover" => :hyperlink_hovers,
    "audioFile" => :audio_files,
    "videoFile" => :video_files,
    "wavAudioFile" => :wav_audio_files
  }

  @doc "Traverses ordered slides and selected related parts under the package read budget."
  @spec read(map(), list()) :: {list(), map()}
  def read(zip, slides), do: Enum.map_reduce(slides, zip, &read_slide/2)

  defp read_slide(%{part: nil} = slide, zip) do
    {Map.merge(slide, %{
       hidden: nil,
       structure: nil,
       relationships: [],
       related_parts: %{},
       complete: false
     }), OPCZIP.warn(zip, {slide.id, :unresolved_slide})}
  end

  defp read_slide(slide, zip) do
    previous_warnings = zip.warnings
    {value, zip} = OPC.xml(zip, slide.part, initial(), &slide_event/2)
    {relationships, zip} = OPC.relationships(zip, slide.part)
    {related, zip} = related_parts(zip, relationships)
    valid = value.root == "sld"
    complete = valid and previous_warnings == zip.warnings
    zip = if valid, do: zip, else: OPCZIP.warn(zip, {slide.part, :invalid_slide_root})

    descriptor = %{
      hidden: if(valid, do: value.hidden),
      structure: finish(value),
      relationships: relationships,
      related_parts: related,
      complete: complete
    }

    {Map.merge(slide, descriptor), zip}
  end

  defp initial,
    do: %{
      root: nil,
      name: nil,
      hidden: false,
      attributes: %{},
      counts: %{},
      placeholder_types: %{},
      hyperlinks: [],
      transitions: [],
      animations: [],
      chart_types: %{}
    }

  defp finish(value),
    do:
      Enum.reduce(
        [:hyperlinks, :transitions, :animations],
        value,
        &Map.update!(&2, &1, fn entries -> Enum.reverse(entries) end)
      )

  defp slide_event({:start, [{root, ns}], attrs}, acc) when ns in @presentation do
    %{
      acc
      | root: root,
        hidden: attrs[{"show", nil}] in ["0", "false"],
        attributes:
          Map.take(
            PPTXStructure.plain(attrs),
            ~w(show showMasterSp showMasterPhAnim clrMapOvr type matchingName preserve userDrawn)
          )
    }
  end

  defp slide_event({:start, [{"cSld", ns}, _], attrs}, acc) when ns in @presentation,
    do: %{acc | name: attrs[{"name", nil}]}

  defp slide_event({:start, [{name, ns} | rest], attrs}, acc) when ns in @presentation do
    acc = increment(acc, @counts[name])
    presentation_field(name, rest, attrs, acc)
  end

  defp slide_event({:start, [{name, ns} | _], attrs}, acc) when ns in @drawing do
    acc = increment(acc, @drawing_counts[name])
    drawing_field(name, attrs, acc)
  end

  defp slide_event({:start, [{name, ns}], _}, acc) when ns in @chart,
    do: chart_field(name, %{acc | root: name})

  defp slide_event({:start, [{name, ns} | _], _}, acc) when ns in @chart,
    do: chart_field(name, acc)

  defp slide_event({:start, [{"media", @p14} | _], _}, acc), do: increment(acc, :media_nodes)
  defp slide_event(_, acc), do: acc

  defp increment(acc, nil), do: acc
  defp increment(acc, key), do: update_in(acc, [:counts, key], fn n -> (n || 0) + 1 end)

  defp presentation_field("ph", _, attrs, acc),
    do:
      update_in(
        acc,
        [:placeholder_types],
        &PPTXStructure.histogram(&1, attrs[{"type", nil}] || "obj")
      )

  defp presentation_field("cNvSpPr", _, attrs, acc) do
    if attrs[{"txBox", nil}] in ["1", "true"], do: increment(acc, :text_boxes), else: acc
  end

  defp presentation_field("transition", _, attrs, acc) do
    value = %{
      attributes: Map.take(PPTXStructure.plain(attrs), ~w(spd advClick advTm)),
      duration: attrs[{"dur", @p14}],
      effects: []
    }

    %{acc | transitions: PPTXStructure.take(acc.transitions, value, 128)}
  end

  defp presentation_field(
         name,
         [{"transition", ns} | _],
         attrs,
         %{transitions: [transition | tail]} = acc
       )
       when ns in @presentation do
    effect = %{
      type: name,
      attributes: Map.take(PPTXStructure.plain(attrs), ~w(dir orient thruBlk spokes in out))
    }

    transition = %{transition | effects: PPTXStructure.take(transition.effects, effect, 32)}
    %{acc | transitions: [transition | tail]}
  end

  defp presentation_field("cTn", _, attrs, acc) do
    value =
      Map.take(
        PPTXStructure.plain(attrs),
        ~w(id dur nodeType presetID presetClass presetSubtype restart repeatCount repeatDur fill autoRev)
      )

    %{acc | animations: PPTXStructure.take(acc.animations, value, 1024)}
  end

  defp presentation_field(_, _, _, acc), do: acc

  defp drawing_field(name, attrs, acc) when name in ["hlinkClick", "hlinkHover"] do
    value = %{
      kind: name,
      relationship_id: PPTXStructure.relationship_id(attrs),
      action_present: is_binary(attrs[{"action", nil}])
    }

    %{acc | hyperlinks: PPTXStructure.take(acc.hyperlinks, value, 1024)}
  end

  defp drawing_field(_, _, acc), do: acc

  defp chart_field("chart", acc), do: increment(acc, :chart_references)

  defp chart_field(name, acc) when name in ["ser", "catAx", "valAx", "dateAx", "serAx", "legend"],
    do: increment(acc, name)

  defp chart_field(name, acc) do
    if String.ends_with?(name, "Chart"),
      do: %{acc | chart_types: PPTXStructure.histogram(acc.chart_types, name)},
      else: acc
  end

  defp related_parts(zip, rels) do
    Enum.reduce(["slideLayout", "notesSlide", "comments", "chart"], {%{}, zip}, fn kind,
                                                                                   {acc, state} ->
      candidates =
        Enum.filter(rels, &(&1.present and OPC.relationship_type?(&1.type, kind)))
        |> Enum.take(128)

      {parts, state} = Enum.map_reduce(candidates, state, &related/2)
      {Map.put(acc, kind, parts), state}
    end)
  end

  defp related(rel, zip) do
    {value, zip} = OPC.xml(zip, rel.part, initial(), &slide_event/2)
    {relationships, zip} = OPC.relationships(zip, rel.part)
    {Map.merge(finish(value), %{part: rel.part, relationships: relationships}), zip}
  end
end
