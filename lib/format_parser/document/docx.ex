defmodule FormatParser.Document.DOCX do
  @moduledoc """
  DOCX (WordprocessingML) metadata extractor using bounded OPC ZIP/XML
  readers. Does not extract body text, run macros, follow external links or
  read embedded payloads.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{DOCXStructure, OPC, OPCInventory, OPCProperties, OPCZIP}

  @main_types [
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.template.main+xml",
    "application/vnd.ms-word.document.macroEnabled.main+xml",
    "application/vnd.ms-word.template.macroEnabledTemplate.main+xml"
  ]

  @doc "Recognizes a valid DOCX package from root relationships and main-part types."
  @spec detect(map(), map()) :: binary() | nil
  def detect(zip, package) do
    candidate = OPC.related(package.relationships, "officeDocument")

    if is_binary(candidate) and not is_nil(OPCZIP.entry(zip, candidate)) and
         OPC.content_type(package.content_types, candidate) in @main_types,
       do: candidate
  end

  @doc "Extracts DOCX metadata from a validated package directory."
  @spec parse(map(), map(), binary()) :: Document.t()
  def parse(zip, package, main) do
    {properties, zip} = OPCProperties.read(zip, package.relationships)
    {relationships, zip} = OPC.relationships(zip, main)
    {structure, zip} = DOCXStructure.read(zip, main, relationships)
    inventory = OPCInventory.read(zip, package.content_types)
    main_type = OPC.content_type(package.content_types, main)

    %Document{
      format: :docx,
      intrinsics: %{
        properties: properties,
        page_count: properties.extended[:pages],
        page_count_source:
          if(is_integer(properties.extended[:pages]),
            do: :declared_extended_properties,
            else: :unknown
          ),
        main_part: main,
        main_content_type: main_type,
        conformance: conformance(structure.root_namespace),
        structure: structure,
        package: inventory,
        root_relationships: package.relationships,
        relationships: relationships,
        external_relationship_count: count_external(package.relationships ++ relationships),
        macro_enabled:
          String.contains?(main_type || "", "macroEnabled") or inventory.macro_parts != [],
        signatures_present: inventory.signature_parts != [],
        complete: zip.warnings == [] and not is_nil(structure.root_namespace),
        warnings: Enum.reverse(zip.warnings)
      }
    }
  end

  defp conformance("http://schemas.openxmlformats.org/wordprocessingml/2006/main"),
    do: :transitional

  defp conformance("http://purl.oclc.org/ooxml/wordprocessingml/main"), do: :strict
  defp conformance(_), do: nil

  defp count_external(rels), do: Enum.count(rels, &(&1.mode == "External"))
end
