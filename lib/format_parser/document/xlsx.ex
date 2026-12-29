defmodule FormatParser.Document.XLSX do
  @moduledoc """
  SpreadsheetML metadata, using bounded OPC ZIP/XML readers. Cell values,
  formula text, shared string contents and embedded payloads are not retained;
  no calculation, external access or macros are executed.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{OPCOffice, XLSXSheet, XLSXStructure}

  @main_types [
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.template.main+xml",
    "application/vnd.ms-excel.sheet.macroEnabled.main+xml",
    "application/vnd.ms-excel.template.macroEnabled.main+xml",
    "application/vnd.ms-excel.addin.macroEnabled.main+xml"
  ]

  @doc "Recognizes a SpreadsheetML package via its main-part type and root relationship."
  @spec detect(map(), map()) :: binary() | nil
  def detect(zip, package), do: OPCOffice.detect(zip, package, @main_types)

  @doc "Extracts workbook, sheet and package metadata."
  @spec parse(map(), map(), binary()) :: Document.t()
  def parse(zip, package, main) do
    {common, zip} = OPCOffice.prepare(zip, package, main)
    {workbook, zip} = XLSXStructure.workbook(zip, main, common.relationships)
    {sheets, zip} = XLSXSheet.read(zip, workbook.sheets, common.relationships)
    {styles, zip} = XLSXStructure.styles(zip, common.relationships)
    {strings, zip} = XLSXStructure.shared_strings(zip, common.relationships)
    {extras, zip} = XLSXStructure.related_parts(zip, common.relationships)

    %Document{
      format: :xlsx,
      intrinsics:
        Map.merge(
          OPCOffice.finish(common, zip, workbook.root_namespace, "spreadsheetml", sheets),
          %{
            workbook: Map.delete(workbook, :sheets),
            sheet_count: workbook.sheet_count,
            sheets: sheets,
            styles: styles,
            shared_strings: strings,
            related_parts: extras
          }
        )
    }
  end
end
