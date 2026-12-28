defmodule FormatParser.Document.ODPSlide do
  @moduledoc """
  ODF presentation page structure and selected drawing, notes, transition,
  animation and table descriptors. Text, actions, media and payloads are not
  retained or executed. Table repetitions use the ODS arithmetic reader.
  """
  alias FormatParser.Document.{ODFPackage, ODFStyles, ODSSheet}
  @office "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
  @draw "urn:oasis:names:tc:opendocument:xmlns:drawing:1.0"
  @presentation "urn:oasis:names:tc:opendocument:xmlns:presentation:1.0"
  @text "urn:oasis:names:tc:opendocument:xmlns:text:1.0"
  @table "urn:oasis:names:tc:opendocument:xmlns:table:1.0"
  @chart "urn:oasis:names:tc:opendocument:xmlns:chart:1.0"
  @anim "urn:oasis:names:tc:opendocument:xmlns:animation:1.0"
  @smil "urn:oasis:names:tc:opendocument:xmlns:smil-compatible:1.0"
  @style "urn:oasis:names:tc:opendocument:xmlns:style:1.0"
  @xlink "http://www.w3.org/1999/xlink"
  @xml "http://www.w3.org/XML/1998/namespace"
  @shapes %{
    "rect" => :rectangles,
    "line" => :lines,
    "polyline" => :polylines,
    "polygon" => :polygons,
    "circle" => :circles,
    "ellipse" => :ellipses,
    "path" => :paths,
    "custom-shape" => :custom_shapes,
    "connector" => :connectors,
    "g" => :groups,
    "frame" => :frames,
    "text-box" => :text_boxes,
    "image" => :images,
    "object" => :objects,
    "object-ole" => :ole_objects,
    "plugin" => :plugins,
    "control" => :controls,
    "page-thumbnail" => :page_thumbnails,
    "caption" => :captions
  }
  @timing ~w(par seq iterate animate animateColor animateMotion animateTransform set audio command transitionFilter)
  @counts %{
    @draw => @shapes,
    @text => %{
      "p" => :paragraphs,
      "h" => :headings,
      "span" => :spans,
      "a" => :hyperlinks,
      "list" => :lists,
      "list-item" => :list_items
    },
    @table => %{"table" => :tables, "table-row" => :table_rows, "table-cell" => :table_cells},
    @chart => %{"chart" => :charts, "series" => :chart_series},
    @office => %{"annotation" => :annotations, "annotation-end" => :annotation_ends},
    @presentation => %{
      "notes" => :notes,
      "animations" => :legacy_animation_groups,
      "show-shape" => :show_shapes,
      "hide-shape" => :hide_shapes,
      "show-text" => :show_text,
      "hide-text" => :hide_text,
      "dim" => :dim_nodes,
      "play" => :play_nodes,
      "sound" => :sound_nodes
    },
    @anim => Map.new(@timing, &{&1, &1})
  }

  @doc "Creates an ordered presentation page descriptor and bounded accumulators."
  @spec new(map(), pos_integer()) :: map()
  def new(attrs, index) do
    %{
      index: index,
      name: attrs[{"name", @draw}],
      id: attrs[{"id", @draw}] || attrs[{"id", @xml}],
      style: attrs[{"style-name", @draw}],
      master_page: attrs[{"master-page-name", @draw}],
      presentation_layout: attrs[{"presentation-page-layout-name", @presentation}],
      visibility: attrs[{"visibility", @presentation}],
      header: attrs[{"use-header-name", @presentation}],
      footer: attrs[{"use-footer-name", @presentation}],
      date_time: attrs[{"use-date-time-name", @presentation}],
      counts: %{},
      notes_counts: %{},
      annotation_counts: %{},
      style_usage: %{},
      placeholder_classes: %{},
      animations: [],
      animation_count: 0,
      transitions: [],
      references: [],
      tables: [],
      current_table: nil,
      table_count: 0,
      invalid_repeats: 0,
      notes_page_layout: nil,
      annotations: []
    }
  end

  @doc "Processes page-level structural XML events; body and notes counts are separate."
  @spec event(term(), map()) :: map()
  def event({:start, [{"table", @table} | path], attrs} = evt, slide) do
    slide = count(slide, @table, "table", path)
    table_start(slide, attrs, evt, path)
  end

  def event({:end, [{"table", @table} | path]}, %{current_table: table} = slide)
      when is_map(table) do
    if Enum.member?(path, {"table", @table}), do: slide, else: table_end(slide, table)
  end

  def event({:start, [{name, ns} | path], attrs} = evt, slide) do
    slide = count(slide, ns, name, path)
    slide = table_event(slide, evt)
    field(ns, name, path, attrs, slide)
  end

  def event(evt, slide), do: table_event(slide, evt)

  defp count(slide, ns, name, path) do
    key = get_in(@counts, [ns, name])
    group = scope(path)
    if key, do: update_in(slide, [group, key], fn n -> (n || 0) + 1 end), else: slide
  end

  defp scope(path) do
    cond do
      {"annotation", @office} in path -> :annotation_counts
      {"notes", @presentation} in path -> :notes_counts
      true -> :counts
    end
  end

  defp table_start(%{current_table: nil} = slide, attrs, _, path) do
    table = ODSSheet.new(attrs, slide.table_count + 1)

    %{
      slide
      | current_table: %{data: table, scope: scope(path)},
        table_count: slide.table_count + 1
    }
  end

  defp table_start(slide, _, evt, _), do: table_event(slide, evt)

  defp table_event(%{current_table: %{data: data} = table} = slide, evt),
    do: %{slide | current_table: %{table | data: ODSSheet.event(evt, data)}}

  defp table_event(slide, _), do: slide

  defp table_end(slide, table) do
    raw = table.data
    widths = raw.dimensions
    dimensions = Map.put(widths, :columns, max(widths.declared_columns, widths.max_row_width))

    value =
      Map.take(raw, [:index, :name, :style, :counts, :logical_counts, :invalid_repeats])
      |> Map.merge(%{
        scope: table.scope,
        dimensions: dimensions,
        merges: Enum.reverse(raw.merges)
      })

    %{
      slide
      | current_table: nil,
        tables: ODFPackage.take(slide.tables, value, 512),
        invalid_repeats: slide.invalid_repeats + raw.invalid_repeats
    }
  end

  defp field(@presentation, "notes", _, attrs, slide),
    do: %{slide | notes_page_layout: attrs[{"page-layout-name", @style}]}

  defp field(@office, "annotation", _, attrs, slide),
    do: %{
      slide
      | annotations:
          ODFPackage.take(
            slide.annotations,
            %{name: attrs[{"name", @office}] || attrs[{"name", @draw}]},
            512
          )
    }

  defp field(@draw, name, path, attrs, slide) when is_map_key(@shapes, name) do
    slide = shape_style(slide, attrs, path)

    if name in ["image", "object", "object-ole", "plugin"],
      do: reference(slide, name, attrs, path),
      else: slide
  end

  defp field(ns, name, path, attrs, slide)
       when (ns in [@text, @draw] and name == "a") or
              (ns == @presentation and name == "sound"),
       do: reference(slide, name, attrs, path)

  defp field(@anim, name, path, attrs, slide) when name in @timing do
    value = %{
      kind: name,
      scope: scope(path),
      id: attrs[{"id", @xml}],
      timing:
        ODFPackage.attributes(attrs, @smil)
        |> Map.take(
          ~w(begin end dur repeatCount repeatDur fill restart targetElement autoReverse)
        ),
      preset:
        ODFPackage.attributes(attrs, @presentation)
        |> Map.take(~w(node-type preset-class preset-id preset-sub-type))
    }

    slide = %{
      slide
      | animation_count: slide.animation_count + 1,
        animations: ODFPackage.take(slide.animations, value, 1024)
    }

    slide = if name == "audio", do: reference(slide, name, attrs, path), else: slide
    if name == "transitionFilter", do: transition(slide, attrs), else: slide
  end

  defp field(_, _, _, _, slide), do: slide

  defp transition(slide, attrs) do
    value =
      ODFPackage.attributes(attrs, @smil)
      |> Map.take(~w(type subtype direction fadeColor dur begin))

    %{slide | transitions: ODFPackage.take(slide.transitions, value, 128)}
  end

  defp shape_style(slide, attrs, path) do
    if scope(path) == :counts do
      style = attrs[{"style-name", @draw}] || attrs[{"style-name", @presentation}]
      class = attrs[{"class", @presentation}]

      %{
        slide
        | style_usage: ODFStyles.histogram(slide.style_usage, style),
          placeholder_classes: ODFStyles.histogram(slide.placeholder_classes, class)
      }
    else
      slide
    end
  end

  defp reference(slide, name, attrs, path) do
    href = attrs[{"href", @xlink}]
    value = %{kind: name, href: href, scope: scope(path)}

    if is_binary(href),
      do: %{slide | references: ODFPackage.take(slide.references, value, 2048)},
      else: slide
  end

  @doc "Finalizes page descriptor order, resource presence and master/layout/style references."
  @spec finish(map(), map(), map()) :: map()
  def finish(slide, zip, lookups) do
    page_properties = lookup_props(slide.style, lookups, 16)
    master = lookups.masters[slide.master_page]
    layout = if master, do: lookups.page_layouts[master.page_layout]
    notes_layout = slide.notes_page_layout || if(master, do: master.notes_page_layout)
    notes_canvas = lookups.page_layouts[notes_layout]

    hidden =
      (slide.visibility || page_properties.presentation["visibility"]) in ["hidden", "false", "0"]

    result =
      slide
      |> Map.drop([:current_table])
      |> Map.merge(%{
        hidden: hidden,
        page_properties: page_properties,
        canvas: canvas(layout),
        notes_canvas: canvas(notes_canvas),
        master: master,
        presentation_layout_descriptor: lookups.presentation_layouts[slide.presentation_layout]
      })

    result =
      Enum.reduce(
        [:animations, :transitions, :tables, :annotations],
        result,
        &Map.update!(&2, &1, fn values -> Enum.reverse(values) end)
      )

    Map.update!(result, :references, fn refs ->
      refs |> Enum.reverse() |> Enum.map(&Map.merge(&1, ODFPackage.reference(zip, &1.href)))
    end)
  end

  defp lookup_props(_, _, 0), do: %{presentation: %{}, smil: %{}, drawing: %{}}
  defp lookup_props(nil, _, _), do: %{presentation: %{}, smil: %{}, drawing: %{}}

  defp lookup_props(name, lookups, remaining) do
    parent = lookup_props(lookups.parents[name], lookups, remaining - 1)
    child = Map.get(lookups.page_properties, name, %{})
    Map.merge(parent, child, fn _, a, b -> Map.merge(a, b) end)
  end

  defp canvas(nil), do: nil

  defp canvas(layout) do
    geometry = layout[:geometry] || %{}

    %{
      layout: layout.name,
      width: geometry["page-width"],
      height: geometry["page-height"],
      orientation: layout.properties["print-orientation"]
    }
  end
end
