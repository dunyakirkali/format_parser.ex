defmodule FormatParser.Document.ODP do
  @moduledoc """
  ODF presentation metadata via shared package, root properties, styles and
  settings. Ordered presentation pages and structural descriptors only; no
  slide/notes/comment text, linked resource retrieval, macros or execution.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{ODFMetadata, ODFPackage, ODFSettings, ODFStyles, ODPSlide, OPCZIP}
  @office "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
  @draw "urn:oasis:names:tc:opendocument:xmlns:drawing:1.0"
  @presentation "urn:oasis:names:tc:opendocument:xmlns:presentation:1.0"
  @style "urn:oasis:names:tc:opendocument:xmlns:style:1.0"
  @settings_keys ~w(start-page show endless pause animations transition-on-click full-screen mouse-visible mouse-as-pen show-logo stay-on-top force-manual presentation-start-page)
  @max_slides 1024

  @doc "Reads an ODP package, presentation settings and ordered slide metadata."
  @spec parse(map(), binary()) :: Document.t()
  def parse(zip, mime) do
    {package, zip} = ODFPackage.read(zip, mime)
    {metadata, zip} = ODFMetadata.read(zip)
    {styles, zip} = ODFStyles.read(zip)
    {settings, zip} = ODFSettings.read(zip)
    {value, zip} = ODFPackage.xml(zip, "content.xml", initial(), &event/2, true)
    zip = validate(zip, value)
    automatic = ODFStyles.finish(value.styles)
    lookups = lookups(styles, automatic)
    slides = value.slides |> Enum.reverse() |> Enum.map(&ODPSlide.finish(&1, zip, lookups))
    structure = finish(value)
    canvas = Enum.find_value(slides, & &1.canvas)

    %Document{
      format: :odp,
      intrinsics: %{
        mimetype: mime,
        version: value.version || metadata.version || package.version,
        properties: metadata,
        slide_count: value.slide_count,
        hidden_slide_count: Enum.count(slides, & &1.hidden),
        slides: slides,
        canvas: canvas,
        presentation: structure,
        automatic_styles: automatic,
        styles: styles,
        settings: settings,
        package: package,
        security: package.security,
        complete: zip.warnings == [] and value.root and value.body,
        warnings: Enum.reverse(zip.warnings)
      }
    }
  end

  defp initial,
    do: %{
      version: nil,
      root: false,
      body: false,
      styles: ODFStyles.initial(),
      slide_count: 0,
      slides: [],
      current_slide: nil,
      settings: %{},
      custom_shows: [],
      show_count: 0,
      declarations: [],
      declaration_count: 0,
      scripts_container_present: false
    }

  defp event({:start, [{"document-content", @office}], attrs}, acc),
    do: %{acc | root: true, version: attrs[{"version", @office}]}

  defp event(
         {:start, [{"presentation", @office}, {"body", @office}, {"document-content", @office}],
          _},
         acc
       ),
       do: %{acc | body: true}

  defp event({:start, [{"scripts", @office} | _], _}, acc),
    do: %{acc | scripts_container_present: true}

  defp event(
         {:start, [{"page", @draw}, {"presentation", @office}, {"body", @office} | _], attrs},
         acc
       ) do
    count = acc.slide_count + 1
    current = if count <= @max_slides, do: ODPSlide.new(attrs, count)
    %{acc | current_slide: current, slide_count: count}
  end

  defp event(
         {:end, [{"page", @draw}, {"presentation", @office}, {"body", @office} | _]},
         %{current_slide: slide} = acc
       )
       when is_map(slide),
       do: %{acc | current_slide: nil, slides: [slide | acc.slides]}

  defp event(evt, %{current_slide: slide} = acc) when is_map(slide),
    do: %{acc | current_slide: ODPSlide.event(evt, slide)}

  defp event({:start, [{"settings", @presentation}, {"presentation", @office} | _], attrs}, acc),
    do: %{acc | settings: ODFPackage.attributes(attrs, @presentation) |> Map.take(@settings_keys)}

  defp event({:start, [{"show", @presentation}, {"settings", @presentation} | _], attrs}, acc) do
    pages = attrs[{"pages", @presentation}]

    ids =
      if is_binary(pages),
        do: pages |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.take(1024),
        else: []

    value = %{name: attrs[{"name", @presentation}], pages: ids}

    %{
      acc
      | custom_shows: ODFPackage.take(acc.custom_shows, value, 256),
        show_count: acc.show_count + 1
    }
  end

  defp event({:start, [{name, @presentation}, {"presentation", @office} | _], attrs}, acc)
       when name in ["header-decl", "footer-decl", "date-time-decl"] do
    value = %{
      kind: name,
      name: attrs[{"name", @presentation}],
      source: attrs[{"source", @presentation}],
      data_style: attrs[{"data-style-name", @style}]
    }

    %{
      acc
      | declarations: ODFPackage.take(acc.declarations, value, 512),
        declaration_count: acc.declaration_count + 1
    }
  end

  defp event(evt, acc), do: %{acc | styles: ODFStyles.event(evt, acc.styles)}

  defp lookups(styles, automatic) do
    definitions = styles.styles ++ automatic.styles

    %{
      masters: Map.new(styles.master_pages ++ automatic.master_pages, &{&1.name, &1}),
      page_layouts: Map.new(styles.page_layouts ++ automatic.page_layouts, &{&1.name, &1}),
      presentation_layouts:
        Map.new(styles.presentation_layouts ++ automatic.presentation_layouts, &{&1.name, &1}),
      page_properties:
        Map.merge(styles.drawing_page_properties, automatic.drawing_page_properties),
      parents:
        definitions
        |> Enum.filter(&(&1["family"] == "drawing-page"))
        |> Map.new(&{&1["name"], &1["parent-style-name"]})
    }
  end

  defp validate(zip, value) do
    zip = if value.root and value.body, do: zip, else: OPCZIP.warn(zip, :invalid_odp_content_root)

    zip =
      if value.slide_count > length(value.slides), do: OPCZIP.warn(zip, :slide_limit), else: zip

    zip =
      if Enum.any?(value.slides, &(&1.invalid_repeats > 0)),
        do: OPCZIP.warn(zip, :invalid_or_clipped_presentation_table_repeats),
        else: zip

    if value.show_count > length(value.custom_shows) or
         value.declaration_count > length(value.declarations),
       do: OPCZIP.warn(zip, :presentation_descriptor_limit),
       else: zip
  end

  defp finish(value) do
    value
    |> Map.drop([:root, :body, :styles, :current_slide, :slides])
    |> Map.update!(:custom_shows, &Enum.reverse/1)
    |> Map.update!(:declarations, &Enum.reverse/1)
  end
end
