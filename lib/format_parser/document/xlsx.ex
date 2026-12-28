defmodule FormatParser.Document.XLSX do
  @moduledoc """
  SpreadsheetML metadata, using bounded OPC ZIP/XML readers. Cell values,
  formula text, shared string contents and embedded payloads are not retained;
  no calculation, external access or macros are executed.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{OPC, OPCInventory, OPCProperties, OPCZIP, XLSXSheet, XLSXStructure}

  @main_types [
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.template.main+xml",
    "application/vnd.ms-excel.sheet.macroEnabled.main+xml",
    "application/vnd.ms-excel.template.macroEnabled.main+xml",
    "application/vnd.ms-excel.addin.macroEnabled.main+xml"
  ]

  @doc "Recognizes a SpreadsheetML package via its main-part type and root relationship."
  @spec detect(map(), map()) :: binary() | nil
  def detect(zip, package) do
    candidate = OPC.related(package.relationships, "officeDocument")

    if is_binary(candidate) and not is_nil(OPCZIP.entry(zip, candidate)) and
         OPC.content_type(package.content_types, candidate) in @main_types,
       do: candidate
  end

  @doc "Extracts workbook, sheet and package metadata."
  @spec parse(map(), map(), binary()) :: Document.t()
  def parse(zip, package, main) do
    {properties, zip} = OPCProperties.read(zip, package.relationships)
    {relationships, zip} = OPC.relationships(zip, main)
    {workbook, zip} = XLSXStructure.workbook(zip, main, relationships)
    {sheets, zip} = XLSXSheet.read(zip, workbook.sheets, relationships)
    {styles, zip} = XLSXStructure.styles(zip, relationships)
    {strings, zip} = XLSXStructure.shared_strings(zip, relationships)
    {extras, zip} = XLSXStructure.related_parts(zip, relationships)
    inventory = OPCInventory.read(zip, package.content_types)
    main_type = OPC.content_type(package.content_types, main)

    %Document{
      format: :xlsx,
      intrinsics: %{
        properties: properties,
        main_part: main,
        main_content_type: main_type,
        conformance: conformance(workbook.root_namespace),
        workbook: Map.delete(workbook, :sheets),
        sheet_count: workbook.sheet_count,
        sheets: sheets,
        styles: styles,
        shared_strings: strings,
        related_parts: extras,
        package: inventory,
        root_relationships: package.relationships,
        relationships: relationships,
        external_relationship_count: count_external(package.relationships, relationships, sheets),
        macro_enabled:
          String.contains?(main_type || "", "macroEnabled") or inventory.macro_parts != [],
        signatures_present: inventory.signature_parts != [],
        complete: zip.warnings == [] and not is_nil(workbook.root_namespace),
        warnings: Enum.reverse(zip.warnings)
      }
    }
  end

  defp conformance("http://schemas.openxmlformats.org/spreadsheetml/2006/main"), do: :transitional
  defp conformance("http://purl.oclc.org/ooxml/spreadsheetml/main"), do: :strict
  defp conformance(_), do: nil

  defp count_external(root, rels, sheets) do
    sheet_count =
      Enum.reduce(sheets, 0, fn sheet, acc ->
        acc + Enum.count(sheet.relationships, &(&1.mode == "External"))
      end)

    Enum.count(root ++ rels, &(&1.mode == "External")) + sheet_count
  end
end
