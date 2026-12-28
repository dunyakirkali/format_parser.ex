defmodule FormatParser.Document.OPCProperties do
  @moduledoc """
  Shared ECMA-376 core, extended and custom document properties. Core and
  extended names are namespace checked; custom values preserve explicit types.
  """
  alias FormatParser.Document.OPC
  @cp "http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
  @dc "http://purl.org/dc/elements/1.1/"
  @dct "http://purl.org/dc/terms/"
  @extended [
    "http://schemas.openxmlformats.org/officeDocument/2006/extended-properties",
    "http://purl.oclc.org/ooxml/officeDocument/extendedProperties"
  ]
  @custom [
    "http://schemas.openxmlformats.org/officeDocument/2006/custom-properties",
    "http://purl.oclc.org/ooxml/officeDocument/customProperties"
  ]
  @vt [
    "http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes",
    "http://purl.oclc.org/ooxml/officeDocument/docPropsVTypes"
  ]
  @core_fields %{
    {"title", @dc} => :title,
    {"subject", @dc} => :subject,
    {"creator", @dc} => :creator,
    {"description", @dc} => :description,
    {"identifier", @dc} => :identifier,
    {"language", @dc} => :language,
    {"keywords", @cp} => :keywords,
    {"lastModifiedBy", @cp} => :last_modified_by,
    {"revision", @cp} => :revision,
    {"category", @cp} => :category,
    {"contentStatus", @cp} => :content_status,
    {"version", @cp} => :version,
    {"lastPrinted", @cp} => :last_printed,
    {"created", @dct} => :created,
    {"modified", @dct} => :modified
  }
  @extended_fields %{
    "Application" => :application,
    "AppVersion" => :application_version,
    "Company" => :company,
    "Manager" => :manager,
    "Template" => :template,
    "TotalTime" => :total_time_minutes,
    "Pages" => :pages,
    "Words" => :words,
    "Characters" => :characters,
    "CharactersWithSpaces" => :characters_with_spaces,
    "Lines" => :lines,
    "Paragraphs" => :paragraphs,
    "Slides" => :slides,
    "Notes" => :notes,
    "HiddenSlides" => :hidden_slides,
    "MMClips" => :multimedia_clips,
    "PresentationFormat" => :presentation_format,
    "DocSecurity" => :document_security,
    "ScaleCrop" => :scale_crop,
    "LinksUpToDate" => :links_up_to_date,
    "SharedDoc" => :shared_document,
    "HyperlinksChanged" => :hyperlinks_changed,
    "HyperlinkBase" => :hyperlink_base
  }
  @numeric [
    :total_time_minutes,
    :pages,
    :words,
    :characters,
    :characters_with_spaces,
    :lines,
    :paragraphs,
    :slides,
    :notes,
    :hidden_slides,
    :multimedia_clips,
    :document_security
  ]
  @bool [:scale_crop, :links_up_to_date, :shared_document, :hyperlinks_changed]
  @limit 16_384

  @doc "Reads related core, extended and custom property parts."
  @spec read(map(), list()) :: {map(), map()}
  def read(zip, rels) do
    {core, zip} = property_part(zip, rels, "core-properties", "docProps/core.xml", &core/2)

    {extended, zip} =
      property_part(zip, rels, "extended-properties", "docProps/app.xml", &extended/2)

    path = OPC.related(rels, "custom-properties") || "docProps/custom.xml"
    {custom, zip} = OPC.xml(zip, path, %{properties: [], current: nil}, &custom/2)
    {%{core: core, extended: extended, custom: Enum.reverse(custom.properties)}, zip}
  end

  defp property_part(zip, rels, type, default, reducer) do
    {value, zip} = OPC.xml(zip, OPC.related(rels, type) || default, %{}, reducer)
    {Map.new(value, fn {key, v} -> {key, convert(key, v)} end), zip}
  end

  defp core({:text, [tag, {"coreProperties", @cp}], value}, acc),
    do: append(acc, @core_fields[tag], value)

  defp core(_, acc), do: acc

  defp extended({:text, [{tag, ns}, {"Properties", ns}], value}, acc) when ns in @extended,
    do: append(acc, @extended_fields[tag], value)

  defp extended(_, acc), do: acc

  defp append(acc, nil, _), do: acc

  defp append(acc, key, value) do
    previous = Map.get(acc, key, "")

    if byte_size(previous) + byte_size(value) <= @limit,
      do: Map.put(acc, key, previous <> value),
      else: acc
  end

  defp convert(key, value) when key in [:created, :modified, :last_printed], do: date(value)
  defp convert(key, value) when key in @numeric, do: integer(value)
  defp convert(key, value) when key in @bool, do: boolean(value)
  defp convert(_, value), do: value

  defp custom({:start, [{"property", ns}, {"Properties", ns}], attrs}, acc) when ns in @custom do
    property = %{
      name: attrs[{"name", nil}],
      format_id: attrs[{"fmtid", nil}],
      property_id: integer(attrs[{"pid", nil}]),
      link_target: attrs[{"linkTarget", nil}],
      type: nil,
      raw: ""
    }

    %{acc | current: property}
  end

  defp custom(
         {:start, [{type, ns}, {"property", cns}, {"Properties", cns}], _},
         %{current: current} = acc
       )
       when ns in @vt and cns in @custom and is_map(current),
       do: %{acc | current: %{current | type: type}}

  defp custom(
         {:text, [{_, ns}, {"property", cns}, {"Properties", cns}], value},
         %{current: current} = acc
       )
       when ns in @vt and cns in @custom and is_map(current) do
    if byte_size(current.raw) + byte_size(value) <= @limit,
      do: %{acc | current: %{current | raw: current.raw <> value}},
      else: acc
  end

  defp custom({:end, [{"property", ns}, {"Properties", ns}]}, %{current: current} = acc)
       when ns in @custom and is_map(current) do
    property = current |> Map.delete(:raw) |> Map.put(:value, typed(current.type, current.raw))

    %{
      acc
      | current: nil,
        properties:
          if(length(acc.properties) < 512, do: [property | acc.properties], else: acc.properties)
    }
  end

  defp custom(_, acc), do: acc

  defp typed(type, raw)
       when type in ["i1", "i2", "i4", "i8", "int", "ui1", "ui2", "ui4", "ui8", "uint"],
       do: integer(raw)

  defp typed(type, raw) when type in ["r4", "r8", "decimal"], do: number(raw)
  defp typed("bool", raw), do: boolean(raw)
  defp typed(type, raw) when type in ["date", "filetime"], do: date(raw)
  defp typed(type, raw) when type in ["lpstr", "lpwstr", "bstr", "cy", "error", "clsid"], do: raw
  defp typed(_, _), do: nil

  defp integer(value) when is_binary(value) and byte_size(value) <= 64 do
    case Integer.parse(String.trim(value)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp integer(_), do: nil

  defp number(value) when byte_size(value) <= 64 do
    case Float.parse(String.trim(value)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp number(_), do: nil
  defp boolean(value) when value in ["true", "1"], do: true
  defp boolean(value) when value in ["false", "0"], do: false
  defp boolean(_), do: nil

  defp date(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, offset} -> %{raw: value, utc: dt, offset_seconds: offset}
      _ -> %{raw: value, utc: nil, offset_seconds: nil}
    end
  end
end
