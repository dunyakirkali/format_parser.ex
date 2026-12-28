defmodule FormatParser.Document.ODFMetadata do
  @moduledoc """
  Shared ODF root meta.xml properties and typed custom metadata. Embedded
  object's meta.xml files are never consulted.
  """
  alias FormatParser.Document.ODFPackage
  @office "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
  @meta "urn:oasis:names:tc:opendocument:xmlns:meta:1.0"
  @dc "http://purl.org/dc/elements/1.1/"
  @xlink "http://www.w3.org/1999/xlink"
  @fields %{
    {"title", @dc} => :title,
    {"subject", @dc} => :subject,
    {"description", @dc} => :description,
    {"creator", @dc} => :creator,
    {"date", @dc} => :modified,
    {"language", @dc} => :language,
    {"initial-creator", @meta} => :initial_creator,
    {"creation-date", @meta} => :created,
    {"printed-by", @meta} => :printed_by,
    {"print-date", @meta} => :printed,
    {"editing-cycles", @meta} => :editing_cycles,
    {"editing-duration", @meta} => :editing_duration,
    {"generator", @meta} => :generator,
    {"keyword", @meta} => :keyword
  }

  @doc "Reads root metadata, statistics, custom properties and inert template links."
  @spec read(map()) :: {map(), map()}
  def read(zip) do
    initial = %{
      version: nil,
      properties: %{},
      keywords: [],
      statistics: %{},
      custom: [],
      links: [],
      current: nil
    }

    {value, zip} = ODFPackage.xml(zip, "meta.xml", initial, &event/2)

    result =
      value
      |> Map.delete(:current)
      |> Map.update!(:keywords, &Enum.reverse/1)
      |> Map.update!(:custom, &Enum.reverse/1)
      |> Map.update!(:links, &Enum.reverse/1)

    {result, zip}
  end

  defp event({:start, [{"document-meta", @office}], attrs}, acc),
    do: %{acc | version: attrs[{"version", @office}]}

  defp event(
         {:start, [{"document-statistic", @meta}, {"meta", @office}, {"document-meta", @office}],
          attrs},
         acc
       ) do
    stats =
      ODFPackage.attributes(attrs, @meta) |> Map.new(fn {k, v} -> {k, ODFPackage.integer(v)} end)

    %{acc | statistics: stats}
  end

  defp event(
         {:start, [{"user-defined", @meta}, {"meta", @office}, {"document-meta", @office}],
          attrs},
         acc
       ) do
    current = %{
      tag: {"user-defined", @meta},
      type: attrs[{"value-type", @meta}] || "string",
      name: attrs[{"name", @meta}],
      raw: ""
    }

    %{acc | current: current}
  end

  defp event({:start, [{name, @meta}, {"meta", @office}, {"document-meta", @office}], attrs}, acc)
       when name in ["template", "auto-reload", "hyperlink-behaviour"] do
    href = attrs[{"href", @xlink}]

    value = %{
      kind: name,
      href: safe_href(href),
      attributes:
        ODFPackage.attributes(attrs, @meta) |> Map.take(~w(date delay target-frame-name))
    }

    %{acc | links: ODFPackage.take(acc.links, value, 128)}
  end

  defp event({:start, [tag, {"meta", @office}, {"document-meta", @office}], _}, acc)
       when is_map_key(@fields, tag),
       do: %{acc | current: %{tag: tag, raw: ""}}

  defp event({:text, [tag | _], text}, %{current: %{tag: tag} = current} = acc) do
    if byte_size(current.raw) + byte_size(text) <= 16_384,
      do: %{acc | current: %{current | raw: current.raw <> text}},
      else: acc
  end

  defp event(
         {:end, [{"user-defined", @meta} | _]},
         %{current: %{tag: {"user-defined", @meta}} = item} = acc
       ) do
    value = Map.merge(Map.delete(item, :tag), %{value: typed(item.type, item.raw)})
    %{acc | current: nil, custom: ODFPackage.take(acc.custom, value, 512)}
  end

  defp event({:end, [tag | _]}, %{current: %{tag: tag, raw: value}} = acc) do
    key = @fields[tag]

    if key == :keyword,
      do: %{acc | current: nil, keywords: ODFPackage.take(acc.keywords, value, 512)},
      else: %{
        acc
        | current: nil,
          properties: Map.put(acc.properties, key, field_value(key, value))
      }
  end

  defp event(_, acc), do: acc

  defp field_value(key, value) when key in [:created, :modified, :printed], do: temporal(value)
  defp field_value(:editing_duration, value), do: duration(value)
  defp field_value(:editing_cycles, value), do: ODFPackage.integer(value)
  defp field_value(_, value), do: value

  @doc "Converts ODF typed scalar metadata, retaining lexical dates and durations."
  @spec typed(binary(), binary()) :: term()
  def typed("boolean", value) when value in ["true", "1"], do: true
  def typed("boolean", value) when value in ["false", "0"], do: false
  def typed(type, value) when type in ["date", "dateTime"], do: temporal(value)
  def typed(type, value) when type in ["time", "duration"], do: duration(value)

  def typed(type, value)
      when type in ["float", "double", "currency", "percentage"] and byte_size(value) <= 64 do
    case Float.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  def typed(type, value) when type in ["int", "long", "short"], do: ODFPackage.integer(value)
  def typed("string", value), do: value
  def typed(_, _), do: nil

  defp temporal(value) when byte_size(value) <= 64 do
    result =
      case DateTime.from_iso8601(value) do
        {:ok, dt, offset} -> %{utc: dt, offset_seconds: offset}
        _ -> local_date(value)
      end

    Map.put(result, :raw, value)
  end

  defp temporal(value), do: %{raw: value}

  defp local_date(value) do
    case NaiveDateTime.from_iso8601(value) do
      {:ok, dt} ->
        %{local_datetime: dt}

      _ ->
        case Date.from_iso8601(value) do
          {:ok, date} -> %{date: date}
          _ -> %{}
        end
    end
  end

  defp duration(value) when byte_size(value) <= 64 do
    # Fixed day/time components only; months/years are calendar-relative.
    case Regex.run(~r/^P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?)?$/, value,
           capture: :all_but_first
         ) do
      nil ->
        %{raw: value, seconds: nil}

      captures ->
        [d, h, m, s] = captures ++ List.duplicate("", 4 - length(captures))

        %{
          raw: value,
          seconds: numeric(d) * 86_400 + numeric(h) * 3600 + numeric(m) * 60 + numeric(s)
        }
    end
  end

  defp duration(value), do: %{raw: value, seconds: nil}
  defp numeric(""), do: 0

  defp numeric(value) do
    case Float.parse(value) do
      {n, ""} -> n
      _ -> 0
    end
  end

  defp safe_href(value) when is_binary(value),
    do: if(Regex.match?(~r/^(data|javascript):/i, value), do: nil, else: value)

  defp safe_href(_), do: nil
end
