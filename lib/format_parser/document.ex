defmodule FormatParser.Document do
  alias __MODULE__

  @moduledoc """
  A Document struct and functions.

  The Document struct contains the fields format, nature, and intrinsics.

  ## Supported Formats

  | Format | Extension | Description |
  |--------|-----------|-------------|
  | `:rtf` | .rtf | Rich Text Format |
  | `:pdf` | .pdf | Portable Document Format |
  | `:docx` | .docx | Microsoft Word (Open XML) |
  | `:doc` | .doc | Microsoft Word (Legacy) |
  | `:xlsx` | .xlsx | Microsoft Excel (Open XML) |
  | `:pptx` | .pptx | Microsoft PowerPoint (Open XML) |
  | `:odt` | .odt | OpenDocument Text |
  | `:ods` | .ods | OpenDocument Spreadsheet |
  | `:odp` | .odp | OpenDocument Presentation |
  | `:odf` | .odf, .otf | OpenDocument Formula |
  | `:epub` | .epub | Electronic Publication |
  | `:mobi` | .mobi, .azw, .azw3 | Mobipocket / Kindle KF8 |

  ## Intrinsics

  Some formats provide additional metadata in the `intrinsics` field:

  - RTF: document information, layout, font/style/color tables and structural counts (see FormatParser.Document.RTF)
  - PDF: page count, geometry, document information, XMP and structural descriptors (see FormatParser.Document.PDF)
  - DOC: compound-file directory, Word FIB, property sets, cached and section metadata (see FormatParser.Document.DOC)
  - DOCX: document properties, package relationships and WordprocessingML structure (see FormatParser.Document.DOCX)
  - XLSX: document properties, workbook and sheet structure, styles, relationships (see FormatParser.Document.XLSX)
  - PPTX: document properties, slide geometry, presentation structure, relationships (see FormatParser.Document.PPTX)
  - EPUB: OCF/OPF 2 and 3 publication metadata, manifest, spine, navigation (see FormatParser.Document.EPUB)
  - ODT: OpenDocument package, root properties, structure, styles and geometry (see FormatParser.Document.ODT)
  - ODS: OpenDocument spreadsheet properties, ordered sheets, dimensions, styles and structure (see FormatParser.Document.ODS)
  - ODP: OpenDocument presentation properties, ordered slides, geometry, styles and structure (see FormatParser.Document.ODP)
  - ODF formula: package properties and MathML structural descriptors (see FormatParser.Document.ODFFormula)

  """

  @typedoc """
  A struct representing a parsed document file.

  ## Fields

    * `:format` - The document format as an atom (e.g., `:pdf`, `:docx`, `:odt`)
    * `:nature` - Always `:document` for document files
    * `:intrinsics` - A map containing format-specific metadata

  """
  @type t :: %__MODULE__{
          format: atom() | nil,
          nature: :document,
          intrinsics: map()
        }
  defstruct [:format, nature: :document, intrinsics: %{}]

  @doc """
  Parses a document from the given input.

  This function attempts to identify document formats by examining magic bytes
  and internal file structure. ZIP-based formats (DOCX, XLSX, PPTX, ODT, ODS, ODP, EPUB)
  are detected by examining their internal file entries.

  ## Arguments

    * `input` - Can be one of:
      * `{:error, binary}` - A tuple containing binary file content (used in parser chain)
      * `binary` - Raw binary file content
      * `any` - Any other value is returned as-is (pass-through for parser chain)

  ## Returns

    * `%FormatParser.Document{}` - When a supported document format is detected
    * `{:error, binary}` - When the format is not recognized (for parser chain)
    * The input unchanged - When input is neither a binary nor an error tuple

  ## Examples

      iex> {:ok, file} = File.read("priv/test.pdf")
      iex> result = FormatParser.Document.parse(file)
      iex> result.format
      :pdf

      iex> FormatParser.Document.parse(%FormatParser.Image{})
      %FormatParser.Image{}

  """
  @spec parse({:error, binary()} | binary() | any()) :: any()
  def parse({:error, file}) when is_binary(file) do
    parse_document(file)
  end

  def parse(file) when is_binary(file) do
    parse_document(file)
  end

  def parse(result) do
    result
  end

  defp parse_document(file) do
    case file do
      <<0x7B, 0x5C, 0x72, 0x74, 0x66, 0x31, _::binary>> -> Document.RTF.parse(file)
      <<"%PDF", _::binary>> -> Document.PDF.parse(file)
      <<_::binary-size(60), "BOOKMOBI", _::binary>> -> Document.MOBI.parse(file)
      <<"PK", 0x03, 0x04, _rest::binary>> -> parse_zip_based_format(file)
      <<0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, _::binary>> -> Document.DOC.parse(file)
      _ -> {:error, file}
    end
  end

  # ZIP-based format detection
  # Searches for characteristic filenames within the ZIP archive
  defp parse_zip_based_format(file) do
    case Document.OPCZIP.open(file) do
      {:ok, zip} ->
        {epub, zip} = Document.EPUB.detect(zip)

        if epub do
          Document.EPUB.parse(zip)
        else
          parse_odf_or_opc(zip, file)
        end

      _ ->
        legacy_zip_detection(
          file,
          contains_zip_entry?(file, "word/"),
          contains_zip_entry?(file, "xl/"),
          contains_zip_entry?(file, "ppt/"),
          epub?(file),
          true
        )
    end
  end

  defp parse_odf_or_opc(zip, file) do
    case Document.ODFPackage.detect(zip) do
      {:odt, mime, zip} ->
        Document.ODT.parse(zip, mime)

      {:ods, mime, zip} ->
        Document.ODS.parse(zip, mime)

      {:odp, mime, zip} ->
        Document.ODP.parse(zip, mime)

      {:odf, mime, zip}
      when mime in [
             "application/vnd.oasis.opendocument.formula",
             "application/vnd.oasis.opendocument.formula-template"
           ] ->
        Document.ODFFormula.parse(zip, mime)

      {:odf, _, _} ->
        %Document{format: :odf}

      {_, _, zip} ->
        {package, zip} = Document.OPC.package(zip)
        parse_opc(zip, package, file)
    end
  end

  defp parse_opc(zip, package, file) do
    docx = Document.DOCX.detect(zip, package)
    xlsx = Document.XLSX.detect(zip, package)
    pptx = Document.PPTX.detect(zip, package)

    cond do
      is_binary(docx) ->
        Document.DOCX.parse(zip, package, docx)

      is_binary(xlsx) ->
        Document.XLSX.parse(zip, package, xlsx)

      is_binary(pptx) ->
        Document.PPTX.parse(zip, package, pptx)

      true ->
        keys = Map.keys(zip.entries)

        legacy_zip_detection(
          file,
          Enum.any?(keys, &String.starts_with?(&1, "word/")),
          Enum.any?(keys, &String.starts_with?(&1, "xl/")),
          Enum.any?(keys, &String.starts_with?(&1, "ppt/")),
          false,
          false
        )
    end
  end

  defp legacy_zip_detection(file, word_entry?, xlsx_entry?, ppt_entry?, epub_entry?, legacy_odf?) do
    cond do
      # EPUB format - check mimetype content
      epub_entry? ->
        %Document{format: :epub, intrinsics: %{complete: false, warnings: [:unverified_package]}}

      # Microsoft Office Open XML formats
      word_entry? ->
        %Document{format: :docx, intrinsics: %{complete: false, warnings: [:unverified_package]}}

      xlsx_entry? ->
        %Document{format: :xlsx, intrinsics: %{complete: false, warnings: [:unverified_package]}}

      ppt_entry? ->
        %Document{format: :pptx, intrinsics: %{complete: false, warnings: [:unverified_package]}}

      legacy_odf? ->
        parse_opendocument_or_unknown(file)

      true ->
        {:error, file}
    end
  end

  # OpenDocument formats - check mimetype content
  defp parse_opendocument_or_unknown(file) do
    cond do
      odt?(file) ->
        %Document{format: :odt, intrinsics: %{complete: false, warnings: [:unverified_package]}}

      ods?(file) ->
        %Document{format: :ods, intrinsics: %{complete: false, warnings: [:unverified_package]}}

      odp?(file) ->
        %Document{format: :odp, intrinsics: %{complete: false, warnings: [:unverified_package]}}

      # Retain formula detection for incomplete archives without reading parts.
      formula?(file) ->
        %Document{format: :odf, intrinsics: %{complete: false, warnings: [:unverified_package]}}

      # Generic OpenDocument (has mimetype but we couldn't identify specific type)
      contains_zip_entry?(file, "mimetype") and contains_zip_entry?(file, "content.xml") ->
        %Document{format: :odf}

      # Not a document format - let other parsers handle it
      true ->
        {:error, file}
    end
  end

  # Check if the ZIP file contains a specific entry/path
  # This searches for the filename in the ZIP central directory or local file headers
  defp contains_zip_entry?(file, entry_name) do
    String.contains?(file, entry_name)
  end

  # OpenDocument Text - mimetype contains "application/vnd.oasis.opendocument.text"
  defp odt?(file) do
    contains_zip_entry?(file, "mimetype") and
      String.contains?(file, "application/vnd.oasis.opendocument.text")
  end

  # OpenDocument Spreadsheet - mimetype contains "application/vnd.oasis.opendocument.spreadsheet"
  defp ods?(file) do
    contains_zip_entry?(file, "mimetype") and
      String.contains?(file, "application/vnd.oasis.opendocument.spreadsheet")
  end

  # OpenDocument Presentation - mimetype contains "application/vnd.oasis.opendocument.presentation"
  defp odp?(file) do
    contains_zip_entry?(file, "mimetype") and
      String.contains?(file, "application/vnd.oasis.opendocument.presentation")
  end

  defp formula?(file),
    do:
      contains_zip_entry?(file, "mimetype") and contains_zip_entry?(file, "content.xml") and
        String.contains?(file, "application/vnd.oasis.opendocument.formula")

  # EPUB - mimetype contains "application/epub+zip"
  defp epub?(file) do
    contains_zip_entry?(file, "mimetype") and
      String.contains?(file, "application/epub+zip")
  end
end
