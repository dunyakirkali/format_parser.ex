defmodule FormatParser.Font.WOFFMetadata do
  @moduledoc """
  Bounded WOFF 1.0 extended metadata XML. Reads recognized inert fields
  and localized text, never resolving resources, markup or scripts.
  """
  alias FormatParser.Document.OPCXML
  @root {"metadata", nil}
  @xml_ns "http://www.w3.org/XML/1998/namespace"
  @max_records 512
  @max_text 16_384

  @doc "Reads well-formed WOFF metadata version 1.0 using the shared DTD-free XML walker."
  @spec parse(binary()) :: {:ok, map()} | :error
  def parse(xml) when byte_size(xml) <= 1024 * 1024 do
    initial = %{
      version: nil,
      records: [],
      count: 0,
      active: nil,
      extensions: 0,
      items: 0,
      limited: false
    }

    {state, complete} = OPCXML.reduce(xml, initial, &event/2)

    if complete and state.version == "1.0" and not state.limited do
      {:ok, summarize(state)}
    else
      :error
    end
  end

  def parse(_), do: :error

  defp summarize(state) do
    records = Enum.reverse(state.records)

    %{
      version: state.version,
      unique_id: first(records, "uniqueid"),
      vendor: first(records, "vendor"),
      licensee: first(records, "licensee"),
      credits: select(records, "credit"),
      description: field(records, "description"),
      license: field(records, "license"),
      copyright: field(records, "copyright"),
      trademark: field(records, "trademark"),
      extensions: Enum.filter(records, &is_integer(&1[:extension]))
    }
  end

  defp first(records, field), do: Enum.find(records, &(&1.field == field))
  defp select(records, field), do: Enum.filter(records, &(&1.field == field))

  defp field(records, name) do
    case first(records, name) do
      nil -> nil
      record -> Map.put(record, :texts, Enum.filter(records, &(&1[:parent] == name)))
    end
  end

  defp event({:start, [@root], attrs}, state), do: %{state | version: attrs[{"version", nil}]}

  defp event({:start, path, attrs}, state) do
    case record(path, attrs, state) do
      nil -> state
      {record, active, state} -> add(state, record, active, path)
    end
  end

  defp event({:text, path, text}, %{active: %{path: base} = active} = state) do
    prefix = Enum.take(path, max(length(path) - length(base), 0))

    if Enum.drop(path, length(prefix)) == base and
         Enum.all?(prefix, &(&1 in [{"span", nil}, {"div", nil}])) do
      size = active.size + byte_size(text)

      if size <= @max_text,
        do: %{state | active: %{active | chunks: [text | active.chunks], size: size}},
        else: %{state | limited: true}
    else
      state
    end
  end

  defp event({:end, path}, %{active: %{path: path} = active} = state) do
    value = active.chunks |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()
    record = Map.put(active.record, :text, value)
    %{state | records: [record | state.records], active: nil}
  end

  defp event(_, state), do: state

  defp add(%{count: count} = state, _, _, _) when count >= @max_records,
    do: %{state | limited: true}

  defp add(state, record, true, path) do
    %{state | count: state.count + 1, active: %{record: record, path: path, chunks: [], size: 0}}
  end

  defp add(state, record, false, _),
    do: %{state | records: [record | state.records], count: state.count + 1}

  defp record([{name, nil}, @root], attrs, state)
       when name in [
              "uniqueid",
              "vendor",
              "licensee",
              "description",
              "license",
              "copyright",
              "trademark"
            ] do
    {%{field: name, attributes: attributes(attrs, name)}, false, state}
  end

  defp record([{"credit", nil}, {"credits", nil}, @root], attrs, state),
    do: {%{field: "credit", attributes: attributes(attrs, "credit")}, false, state}

  defp record([{"text", nil}, {parent, nil}, @root], attrs, state)
       when parent in ["description", "license", "copyright", "trademark"],
       do: {%{field: "text", parent: parent, attributes: attributes(attrs, "text")}, true, state}

  defp record([{"extension", nil}, @root], attrs, state) do
    number = state.extensions + 1

    {%{field: "extension", extension: number, attributes: attributes(attrs, "extension")}, false,
     %{state | extensions: number, items: 0}}
  end

  defp record([{"item", nil}, {"extension", nil}, @root], attrs, state) do
    number = state.items + 1

    {%{
       field: "item",
       extension: state.extensions,
       item: number,
       attributes: attributes(attrs, "item")
     }, false, %{state | items: number}}
  end

  defp record([{"name", nil}, {"extension", nil}, @root], attrs, state),
    do:
      {%{field: "name", extension: state.extensions, attributes: attributes(attrs, "text")}, true,
       state}

  defp record([{name, nil}, {"item", nil}, {"extension", nil}, @root], attrs, state)
       when name in ["name", "value"],
       do:
         {%{
            field: name,
            extension: state.extensions,
            item: state.items,
            attributes: attributes(attrs, "text")
          }, true, state}

  defp record(_, _, _), do: nil

  defp attributes(attrs, field) do
    keys =
      Map.get(
        %{
          "uniqueid" => ["id"],
          "vendor" => ["name", "url", "dir"],
          "credit" => ["name", "url", "role", "dir"],
          "licensee" => ["name", "dir"],
          "description" => ["url"],
          "license" => ["url", "id"],
          "extension" => ["id"],
          "item" => ["id"],
          "text" => ["dir"]
        },
        field,
        []
      )

    values =
      for key <- keys,
          value = attrs[{key, nil}],
          is_binary(value),
          byte_size(value) <= 4096,
          into: %{},
          do: {key, value}

    if field == "text" and is_binary(attrs[{"lang", @xml_ns}]) and
         byte_size(attrs[{"lang", @xml_ns}]) <= 128,
       do: Map.put(values, "lang", attrs[{"lang", @xml_ns}]),
       else: values
  end
end
