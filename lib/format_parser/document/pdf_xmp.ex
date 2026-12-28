defmodule FormatParser.Document.PDFXMP do
  @moduledoc """
  Bounded XMP metadata extraction using the non-resolving XML tokenizer.
  Retains the metadata packet and selected standard RDF property values;
  never expands DTDs or resolves external entities.
  """
  alias FormatParser.Image.{SVGStructure, SVGXML}
  @limit 262_144
  @fields %{
    "http://purl.org/dc/elements/1.1/" =>
      ~w(title creator subject description rights publisher identifier language format),
    "http://ns.adobe.com/xap/1.0/" =>
      ~w(CreateDate ModifyDate MetadataDate CreatorTool Rating Label),
    "http://ns.adobe.com/pdf/1.3/" => ~w(Keywords PDFVersion Producer Trapped),
    "http://www.aiim.org/pdfa/ns/id/" => ~w(part conformance rev amd corrigendum),
    "http://www.aiim.org/pdfua/ns/id/" => ~w(part rev),
    "http://ns.adobe.com/xap/1.0/mm/" => ~w(DocumentID InstanceID OriginalDocumentID)
  }

  @doc "Reads bounded UTF-8/UTF-16 XMP packet and selected namespace-qualified fields."
  @spec parse(binary()) :: map()
  def parse(data) when byte_size(data) <= @limit do
    case xml(data) do
      value when is_binary(value) ->
        {properties, complete} = walk(value, [], %{}, 0)

        %{
          size: byte_size(data),
          xml: :binary.copy(value),
          properties: properties,
          complete: complete
        }

      _ ->
        %{size: byte_size(data), xml: nil, properties: %{}, complete: false}
    end
  end

  def parse(data),
    do: %{size: byte_size(data), xml: nil, properties: %{}, complete: false, limit: :xmp_size}

  defp xml(<<0xFE, 0xFF, data::binary>>), do: unicode(data, {:utf16, :big})
  defp xml(<<0xFF, 0xFE, data::binary>>), do: unicode(data, {:utf16, :little})
  defp xml(<<0xEF, 0xBB, 0xBF, data::binary>>), do: xml(data)
  defp xml(data), do: if(String.valid?(data), do: data)

  defp unicode(data, enc) do
    case :unicode.characters_to_binary(data, enc, :utf8) do
      binary when is_binary(binary) -> binary
      _ -> nil
    end
  end

  defp walk(_, _, props, 10_000), do: {props, false}

  defp walk(data, stack, props, events), do: event(SVGXML.next(data), stack, props, events)
  defp event({:eof}, stack, props, _), do: {props, stack == []}

  defp event({:open, name, attrs, empty, rest}, stack, props, events) when length(stack) < 32 do
    {frame, props} = open(name, attrs, stack, props)
    walk(rest, if(empty, do: stack, else: [frame | stack]), props, events + 1)
  end

  defp event({:close, name, rest}, [%{name: name} | tail], props, events),
    do: walk(rest, tail, props, events + 1)

  defp event({:text, value, rest}, stack, props, events),
    do: walk(rest, stack, add_text(stack, SVGXML.entities(value), props), events + 1)

  defp event({:cdata, value, rest}, stack, props, events),
    do: walk(rest, stack, add_text(stack, value, props), events + 1)

  defp event({kind, _, rest}, stack, props, events) when kind in [:comment, :pi],
    do: walk(rest, stack, props, events + 1)

  defp event(_, _, props, _), do: {props, false}

  defp open(name, attrs, stack, props) do
    parent = List.first(stack) || %{}
    ns = SVGStructure.namespaces(parent[:ns] || %{}, attrs)
    key = field(name, ns) || parent[:key]

    language =
      Enum.find_value(attrs, fn {name, value} -> if name == "xml:lang", do: value end) ||
        parent[:language]

    props =
      Enum.reduce(attrs, props, fn {attr, value}, acc ->
        put(acc, field(attr, ns), value, language)
      end)

    {%{name: name, ns: ns, key: key, language: language}, props}
  end

  defp field(name, ns) do
    case SVGStructure.qualified(name, ns) do
      {local, uri} -> if local in Map.get(@fields, uri, []), do: prefix(uri) <> ":" <> local
    end
  end

  defp prefix("http://purl.org/dc/elements/1.1/"), do: "dc"
  defp prefix("http://ns.adobe.com/xap/1.0/"), do: "xmp"
  defp prefix("http://ns.adobe.com/pdf/1.3/"), do: "pdf"
  defp prefix("http://www.aiim.org/pdfa/ns/id/"), do: "pdfaid"
  defp prefix("http://www.aiim.org/pdfua/ns/id/"), do: "pdfuaid"
  defp prefix("http://ns.adobe.com/xap/1.0/mm/"), do: "xmpMM"

  defp add_text([%{key: key, language: language} | _], value, props),
    do: put(props, key, value, language)

  defp add_text(_, _, props), do: props
  defp put(props, nil, _, _), do: props

  defp put(props, key, value, language) do
    value = String.trim(value)

    if value == "" or byte_size(value) > 4096 do
      props
    else
      entry = %{value: :binary.copy(value), language: language}
      Map.update(props, key, [entry], &append(&1, entry))
    end
  end

  defp append(values, entry) when length(values) < 64, do: values ++ [entry]
  defp append(values, _), do: values
end
