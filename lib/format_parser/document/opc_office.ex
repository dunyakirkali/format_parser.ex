defmodule FormatParser.Document.OPCOffice do
  @moduledoc """
  Shared Office Open XML main-part detection and package metadata.
  Format-specific readers retain control of the structural reads between
  preparing package properties and finalizing warnings and completeness.
  """
  alias FormatParser.Document.{OPC, OPCInventory, OPCProperties, OPCZIP}

  @doc "Recognizes a main Office document part by its root relationship and declared MIME type."
  @spec detect(map(), map(), list(binary())) :: binary() | nil
  def detect(zip, package, allowed_types) do
    candidate = OPC.related(package.relationships, "officeDocument")

    if is_binary(candidate) and not is_nil(OPCZIP.entry(zip, candidate)) and
         OPC.content_type(package.content_types, candidate) in allowed_types,
       do: candidate
  end

  @doc "Reads shared properties and main-part relationships, retaining subsequent ZIP warnings."
  @spec prepare(map(), map(), binary()) :: {map(), map()}
  def prepare(zip, package, main) do
    {properties, zip} = OPCProperties.read(zip, package.relationships)
    {relationships, zip} = OPC.relationships(zip, main)
    inventory = OPCInventory.read(zip, package.content_types)
    main_type = OPC.content_type(package.content_types, main)

    {%{
       properties: properties,
       main_part: main,
       main_content_type: main_type,
       package: inventory,
       root_relationships: package.relationships,
       relationships: relationships,
       macro_enabled:
         String.contains?(main_type || "", "macroEnabled") or inventory.macro_parts != [],
       signatures_present: inventory.signature_parts != []
     }, zip}
  end

  @doc "Finalizes common metadata after the format-specific reader has inspected selected parts."
  @spec finish(map(), map(), binary() | nil, binary(), list(map())) :: map()
  def finish(common, zip, namespace, vocabulary, child_parts \\ []) do
    relationship_count =
      count_external(common.root_relationships) + count_external(common.relationships) +
        Enum.reduce(child_parts, 0, fn part, acc -> acc + count_external(part.relationships) end)

    Map.merge(common, %{
      conformance: conformance(namespace, vocabulary),
      external_relationship_count: relationship_count,
      complete: zip.warnings == [] and not is_nil(namespace),
      warnings: Enum.reverse(zip.warnings)
    })
  end

  defp count_external(rels), do: Enum.count(rels, &(&1.mode == "External"))

  defp conformance(namespace, vocabulary) do
    cond do
      namespace == "http://schemas.openxmlformats.org/" <> vocabulary <> "/2006/main" ->
        :transitional

      namespace == "http://purl.oclc.org/ooxml/" <> vocabulary <> "/main" ->
        :strict

      true ->
        nil
    end
  end
end
