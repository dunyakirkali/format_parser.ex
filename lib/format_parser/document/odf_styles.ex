defmodule FormatParser.Document.ODFStyles do
  @moduledoc """
  Shared ODF style, list, font, page-layout and master-page descriptors.
  Retains selected geometry and identity attributes, not styled text.
  """
  alias FormatParser.Document.ODFPackage
  @office "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
  @style "urn:oasis:names:tc:opendocument:xmlns:style:1.0"
  @table "urn:oasis:names:tc:opendocument:xmlns:table:1.0"
  @draw "urn:oasis:names:tc:opendocument:xmlns:drawing:1.0"
  @presentation "urn:oasis:names:tc:opendocument:xmlns:presentation:1.0"
  @smil "urn:oasis:names:tc:opendocument:xmlns:smil-compatible:1.0"
  @drawing_properties ~w(visibility transition-type transition-style transition-speed duration background-visible background-objects-visible display-header display-footer display-page-number display-date-time)
  @text "urn:oasis:names:tc:opendocument:xmlns:text:1.0"
  @fo "urn:oasis:names:tc:opendocument:xmlns:xsl-fo-compatible:1.0"
  @svg "urn:oasis:names:tc:opendocument:xmlns:svg-compatible:1.0"
  @layout_keys ~w(page-width page-height margin margin-top margin-bottom margin-left margin-right padding padding-top padding-bottom padding-left padding-right)
  @style_keys ~w(name display-name family parent-style-name next-style-name master-page-name list-style-name data-style-name class)
  @max 2048

  @doc "Creates a reusable accumulator for styles.xml or content.xml automatic styles."
  @spec initial() :: map()
  def initial,
    do: %{
      version: nil,
      styles: [],
      style_count: 0,
      current_table_style: nil,
      table_visibility: %{},
      current_drawing_style: nil,
      drawing_page_properties: %{},
      current_presentation_layout: nil,
      presentation_layouts: [],
      families: %{},
      page_layouts: [],
      current_layout: nil,
      master_pages: [],
      current_master: nil,
      list_styles: [],
      current_list: nil,
      font_faces: [],
      number_style_count: 0
    }

  @doc "Reads root styles.xml using a bounded XML event reducer."
  @spec read(map()) :: {map(), map()}
  def read(zip) do
    {value, zip} = ODFPackage.xml(zip, "styles.xml", initial(), &event/2)
    {finish(value), zip}
  end

  @doc "Processes namespace-qualified ODF style events."
  @spec event(term(), map()) :: map()
  def event({:start, [{"document-styles", @office}], attrs}, acc),
    do: %{acc | version: attrs[{"version", @office}]}

  def event({:start, [{name, @style}, {parent, @office} | _], attrs}, acc)
      when name in ["style", "default-style"] and parent in ["styles", "automatic-styles"] do
    value =
      ODFPackage.attributes(attrs, @style)
      |> Map.take(@style_keys)
      |> Map.put("kind", name)
      |> Map.put("scope", parent)

    key = value["family"] || "unknown"

    %{
      acc
      | styles: if(acc.style_count < @max, do: [value | acc.styles], else: acc.styles),
        style_count: acc.style_count + 1,
        families: histogram(acc.families, key),
        current_table_style: if(key == "table", do: value["name"]),
        current_drawing_style: if(key == "drawing-page", do: value["name"])
    }
  end

  def event(
        {:start, [{"table-properties", @style}, {"style", @style} | _], attrs},
        %{current_table_style: name} = acc
      )
      when is_binary(name) and map_size(acc.table_visibility) < @max do
    case attrs[{"display", @table}] do
      value when value in ["true", "1", "false", "0"] ->
        %{acc | table_visibility: Map.put(acc.table_visibility, name, value in ["false", "0"])}

      _ ->
        acc
    end
  end

  def event(
        {:start, [{"drawing-page-properties", @style}, {"style", @style} | _], attrs},
        %{current_drawing_style: name} = acc
      )
      when is_binary(name) and map_size(acc.drawing_page_properties) < @max do
    values = %{
      presentation: ODFPackage.attributes(attrs, @presentation) |> Map.take(@drawing_properties),
      smil: ODFPackage.attributes(attrs, @smil) |> Map.take(~w(type subtype direction fadeColor)),
      drawing: ODFPackage.attributes(attrs, @draw) |> Map.take(~w(fill fill-color opacity))
    }

    %{acc | drawing_page_properties: Map.put(acc.drawing_page_properties, name, values)}
  end

  def event({:end, [{"style", @style} | _]}, acc),
    do: %{acc | current_table_style: nil, current_drawing_style: nil}

  def event({:start, [{"presentation-page-layout", @style} | _], attrs}, acc) do
    %{acc | current_presentation_layout: %{name: attrs[{"name", @style}], placeholders: []}}
  end

  def event(
        {:start, [{"placeholder", @presentation}, {"presentation-page-layout", @style} | _],
         attrs},
        %{current_presentation_layout: layout} = acc
      )
      when is_map(layout) do
    value = %{
      object: attrs[{"object", @presentation}],
      geometry: ODFPackage.attributes(attrs, @svg) |> Map.take(~w(x y width height))
    }

    %{
      acc
      | current_presentation_layout:
          Map.update!(layout, :placeholders, &ODFPackage.take(&1, value, 128))
    }
  end

  def event(
        {:end, [{"presentation-page-layout", @style} | _]},
        %{current_presentation_layout: layout} = acc
      )
      when is_map(layout),
      do: %{
        acc
        | current_presentation_layout: nil,
          presentation_layouts:
            ODFPackage.take(
              acc.presentation_layouts,
              Map.update!(layout, :placeholders, &Enum.reverse/1),
              512
            )
      }

  def event({:start, [{"page-layout", @style}, {parent, @office} | _], attrs}, acc)
      when parent in ["styles", "automatic-styles"] do
    value = %{
      name: attrs[{"name", @style}],
      usage: attrs[{"page-usage", @style}],
      properties: %{}
    }

    %{acc | current_layout: value}
  end

  def event(
        {:start, [{"page-layout-properties", @style}, {"page-layout", @style} | _], attrs},
        %{current_layout: layout} = acc
      )
      when is_map(layout) do
    lexical = ODFPackage.attributes(attrs, @fo) |> Map.take(@layout_keys)

    values =
      Map.merge(
        lexical,
        ODFPackage.attributes(attrs, @style)
        |> Map.take(
          ~w(print-orientation writing-mode num-format first-page-number print page-usage)
        )
      )

    geometry = Map.new(lexical, fn {name, val} -> {name, length_value(val)} end)
    %{acc | current_layout: Map.merge(layout, %{properties: values, geometry: geometry})}
  end

  def event({:end, [{"page-layout", @style} | _]}, %{current_layout: layout} = acc)
      when is_map(layout),
      do: %{
        acc
        | current_layout: nil,
          page_layouts: ODFPackage.take(acc.page_layouts, layout, 512)
      }

  def event({:start, [{"master-page", @style} | _], attrs}, acc) do
    value = %{
      name: attrs[{"name", @style}],
      display_name: attrs[{"display-name", @style}],
      page_layout: attrs[{"page-layout-name", @style}],
      next_style: attrs[{"next-style-name", @style}],
      headers: 0,
      footers: 0,
      notes_page_layout: nil,
      drawing_style: attrs[{"style-name", @draw}]
    }

    %{acc | current_master: value}
  end

  def event(
        {:start, [{name, @style}, {"master-page", @style} | _], _},
        %{current_master: master} = acc
      )
      when is_map(master) and
             name in [
               "header",
               "header-left",
               "header-first",
               "footer",
               "footer-left",
               "footer-first"
             ] do
    key = if String.starts_with?(name, "header"), do: :headers, else: :footers
    %{acc | current_master: Map.update!(master, key, &(&1 + 1))}
  end

  def event(
        {:start, [{"notes", @presentation}, {"master-page", @style} | _], attrs},
        %{current_master: master} = acc
      )
      when is_map(master),
      do: %{
        acc
        | current_master: %{master | notes_page_layout: attrs[{"page-layout-name", @style}]}
      }

  def event({:end, [{"master-page", @style} | _]}, %{current_master: master} = acc)
      when is_map(master),
      do: %{
        acc
        | current_master: nil,
          master_pages: ODFPackage.take(acc.master_pages, master, 512)
      }

  def event({:start, [{name, @text}, {parent, @office} | _], attrs}, acc)
      when name in ["list-style", "outline-style"] and parent in ["styles", "automatic-styles"] do
    %{acc | current_list: %{name: attrs[{"name", @style}], kind: name, levels: []}}
  end

  def event({:start, [{name, @text}, {parent, @text} | _], attrs}, %{current_list: list} = acc)
      when is_map(list) and parent in ["list-style", "outline-style"] and
             name in [
               "list-level-style-number",
               "list-level-style-bullet",
               "list-level-style-image",
               "outline-level-style"
             ] do
    value = %{
      kind: name,
      level: ODFPackage.integer(attrs[{"level", @text}]),
      num_format: attrs[{"num-format", @style}]
    }

    %{acc | current_list: Map.update!(list, :levels, &ODFPackage.take(&1, value, 64))}
  end

  def event({:end, [{name, @text} | _]}, %{current_list: list} = acc)
      when name in ["list-style", "outline-style"] and is_map(list),
      do: %{
        acc
        | current_list: nil,
          list_styles:
            ODFPackage.take(acc.list_styles, Map.update!(list, :levels, &Enum.reverse/1), 512)
      }

  def event({:start, [{"font-face", @style}, {"font-face-decls", @office} | _], attrs}, acc) do
    value = %{
      name: attrs[{"name", @style}],
      family: attrs[{"font-family", @svg}],
      family_generic: attrs[{"font-family-generic", @style}],
      pitch: attrs[{"font-pitch", @style}]
    }

    %{acc | font_faces: ODFPackage.take(acc.font_faces, value, 512)}
  end

  def event(
        {:start,
         [{name, "urn:oasis:names:tc:opendocument:xmlns:datastyle:1.0"}, {parent, @office} | _],
         _},
        acc
      )
      when parent in ["styles", "automatic-styles"] and
             name in [
               "number-style",
               "currency-style",
               "percentage-style",
               "date-style",
               "time-style",
               "boolean-style",
               "text-style"
             ],
      do: Map.update!(acc, :number_style_count, &(&1 + 1))

  def event(_, acc), do: acc

  @doc "Finalizes style summaries in document order."
  @spec finish(map()) :: map()
  def finish(value) do
    result =
      Map.drop(value, [
        :current_layout,
        :current_master,
        :current_list,
        :current_table_style,
        :current_drawing_style,
        :current_presentation_layout
      ])

    Enum.reduce(
      [:styles, :page_layouts, :master_pages, :list_styles, :font_faces, :presentation_layouts],
      result,
      &Map.update!(&2, &1, fn values -> Enum.reverse(values) end)
    )
  end

  @doc "Converts ODF physical lengths to points while retaining their lexical value."
  @spec length_value(term()) :: map() | nil
  def length_value(raw) when is_binary(raw) and byte_size(raw) <= 64 do
    case Float.parse(raw) do
      {n, unit} when unit in ["cm", "mm", "in", "pt", "pc", "px"] and abs(n) <= 1.0e12 ->
        factor =
          %{
            "cm" => 72 / 2.54,
            "mm" => 72 / 25.4,
            "in" => 72,
            "pt" => 1,
            "pc" => 12,
            "px" => 72 / 96
          }[unit]

        %{raw: raw, points: n * factor, unit: unit}

      _ ->
        %{raw: raw, points: nil, unit: nil}
    end
  end

  def length_value(_), do: nil

  @doc "Accumulates a bounded histogram of metadata values."
  @spec histogram(map(), term()) :: map()
  def histogram(map, key) when is_binary(key) and byte_size(key) <= 512 do
    if map_size(map) < 2048 or Map.has_key?(map, key),
      do: Map.update(map, key, 1, &(&1 + 1)),
      else: map
  end

  def histogram(map, _), do: map
end
