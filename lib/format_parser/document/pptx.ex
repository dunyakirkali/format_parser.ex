defmodule FormatParser.Document.PPTX do
  @moduledoc """
  PresentationML metadata through bounded OPC ZIP/XML readers. Does not
  return slide/notes/comment text, execute macros or retrieve linked resources.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{OPC, OPCInventory, OPCProperties, OPCZIP, PPTXSlide, PPTXStructure}

  @main_types [
    "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml",
    "application/vnd.openxmlformats-officedocument.presentationml.slideshow.main+xml",
    "application/vnd.openxmlformats-officedocument.presentationml.template.main+xml",
    "application/vnd.ms-powerpoint.presentation.macroEnabled.main+xml",
    "application/vnd.ms-powerpoint.slideshow.macroEnabled.main+xml",
    "application/vnd.ms-powerpoint.template.macroEnabled.main+xml",
    "application/vnd.ms-powerpoint.addin.macroEnabled.main+xml"
  ]

  @doc "Recognizes a PresentationML main part from OPC root relationships and its type."
  @spec detect(map(), map()) :: binary() | nil
  def detect(zip, package) do
    candidate = OPC.related(package.relationships, "officeDocument")

    if is_binary(candidate) and not is_nil(OPCZIP.entry(zip, candidate)) and
         OPC.content_type(package.content_types, candidate) in @main_types,
       do: candidate
  end

  @doc "Extracts presentation, ordered slide, master/layout, and package metadata."
  @spec parse(map(), map(), binary()) :: Document.t()
  def parse(zip, package, main) do
    {properties, zip} = OPCProperties.read(zip, package.relationships)
    {relationships, zip} = OPC.relationships(zip, main)
    {presentation, zip} = PPTXStructure.presentation(zip, main, relationships)
    {slides, zip} = PPTXSlide.read(zip, presentation.slides)
    {related, zip} = PPTXStructure.related_parts(zip, relationships)
    inventory = OPCInventory.read(zip, package.content_types)
    main_type = OPC.content_type(package.content_types, main)
    hidden_count = Enum.count(slides, &(&1.hidden == true))

    %Document{
      format: :pptx,
      intrinsics: %{
        properties: properties,
        main_part: main,
        main_content_type: main_type,
        conformance: conformance(presentation.root_namespace),
        presentation: Map.delete(presentation, :slides),
        slide_count: presentation.slide_count,
        hidden_slide_count: hidden_count,
        slides: slides,
        slide_size: presentation.slide_size,
        notes_size: presentation.notes_size,
        related_parts: related,
        package: inventory,
        root_relationships: package.relationships,
        relationships: relationships,
        external_relationship_count: count_external(package.relationships, relationships, slides),
        macro_enabled:
          String.contains?(main_type || "", "macroEnabled") or inventory.macro_parts != [],
        signatures_present: inventory.signature_parts != [],
        complete: zip.warnings == [] and not is_nil(presentation.root_namespace),
        warnings: Enum.reverse(zip.warnings)
      }
    }
  end

  defp conformance("http://schemas.openxmlformats.org/presentationml/2006/main"),
    do: :transitional

  defp conformance("http://purl.oclc.org/ooxml/presentationml/main"), do: :strict
  defp conformance(_), do: nil

  defp count_external(root, rels, slides) do
    count =
      Enum.reduce(slides, 0, fn s, acc ->
        acc + Enum.count(s.relationships, &(&1.mode == "External"))
      end)

    Enum.count(root ++ rels, &(&1.mode == "External")) + count
  end
end
