defmodule FormatParser.Document.DOCX do
  @moduledoc """
  DOCX (WordprocessingML) metadata extractor using bounded OPC ZIP/XML
  readers. Does not extract body text, run macros, follow external links or
  read embedded payloads.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{DOCXStructure, OPC, OPCProperties, OPCZIP}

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
    inventory = inventory(zip, package.content_types)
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

  defp inventory(zip, types) do
    entries = zip.entries |> Map.values() |> Enum.sort_by(& &1.name)

    summary =
      Enum.reduce(
        entries,
        %{
          compressed_bytes: 0,
          uncompressed_bytes: 0,
          content_type_counts: %{},
          media_parts: [],
          embedded_parts: [],
          macro_parts: [],
          signature_parts: [],
          custom_xml_parts: []
        },
        fn entry, acc ->
          type = OPC.content_type(types, entry.name)

          entry_summary = %{
            part: entry.name,
            content_type: type,
            size: entry.size,
            compressed_size: entry.compressed_size
          }

          classify(entry_summary, acc, entry)
        end
      )

    Map.put(summary, :part_count, length(entries))
  end

  defp classify(summary, acc, entry) do
    acc = %{
      acc
      | compressed_bytes: acc.compressed_bytes + entry.compressed_size,
        uncompressed_bytes: acc.uncompressed_bytes + entry.size,
        content_type_counts:
          Map.update(acc.content_type_counts, summary.content_type || "unknown", 1, &(&1 + 1))
    }

    category = category(summary)

    if category,
      do: Map.update!(acc, category, &append(&1, summary)),
      else: acc
  end

  defp append(list, summary) when length(list) < 512, do: [summary | list]
  defp append(list, _), do: list

  defp category(%{part: part, content_type: type}) do
    path = String.downcase(part)
    type = type || ""

    cond do
      String.contains?(type, "vbaProject") or String.ends_with?(path, "vbaproject.bin") ->
        :macro_parts

      String.contains?(type, "digital-signature") or String.starts_with?(path, "_xmlsignatures/") ->
        :signature_parts

      true ->
        content_category(path, type)
    end
  end

  defp content_category(path, type) do
    cond do
      String.contains?(path, "/embeddings/") ->
        :embedded_parts

      String.starts_with?(path, "customxml/") ->
        :custom_xml_parts

      String.starts_with?(type, ["image/", "audio/", "video/"]) or
          String.contains?(path, "/media/") ->
        :media_parts

      true ->
        nil
    end
  end
end
