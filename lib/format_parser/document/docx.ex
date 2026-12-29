defmodule FormatParser.Document.DOCX do
  @moduledoc """
  DOCX (WordprocessingML) metadata extractor using bounded OPC ZIP/XML
  readers. Does not extract body text, run macros, follow external links or
  read embedded payloads.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{DOCXStructure, OPCOffice}

  @main_types [
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.template.main+xml",
    "application/vnd.ms-word.document.macroEnabled.main+xml",
    "application/vnd.ms-word.template.macroEnabledTemplate.main+xml"
  ]

  @doc "Recognizes a valid DOCX package from root relationships and main-part types."
  @spec detect(map(), map()) :: binary() | nil
  def detect(zip, package), do: OPCOffice.detect(zip, package, @main_types)

  @doc "Extracts DOCX metadata from a validated package directory."
  @spec parse(map(), map(), binary()) :: Document.t()
  def parse(zip, package, main) do
    {common, zip} = OPCOffice.prepare(zip, package, main)
    {structure, zip} = DOCXStructure.read(zip, main, common.relationships)

    %Document{
      format: :docx,
      intrinsics:
        Map.merge(OPCOffice.finish(common, zip, structure.root_namespace, "wordprocessingml"), %{
          page_count: common.properties.extended[:pages],
          page_count_source:
            if(is_integer(common.properties.extended[:pages]),
              do: :declared_extended_properties,
              else: :unknown
            ),
          structure: structure
        })
    }
  end
end
