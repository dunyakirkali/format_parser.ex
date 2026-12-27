defmodule FormatParser.Image.SVGStructure do
  @moduledoc false
  alias FormatParser.Image.SVGXML

  @svg_ns "http://www.w3.org/2000/svg"
  @xml_ns "http://www.w3.org/XML/1998/namespace"
  @xlink_ns "http://www.w3.org/1999/xlink"
  @max_nodes 10_000
  @max_events 50_000
  @max_attrs 100_000
  @max_depth 128
  @max_text 4 * 1024 * 1024
  @max_refs 4096
  @url ~r/url\(\s*(?:"([^"]*)"|'([^']*)'|([^\s)]+))\s*\)/i

  @doc "Resolves declared namespaces as binary keys, never creating atoms."
  @spec namespaces(map(), list()) :: map()
  def namespaces(parent, attrs) do
    Enum.reduce(attrs, Map.put(parent, "xml", @xml_ns), fn
      {"xmlns", uri}, ns -> Map.put(ns, "", if(uri == "", do: nil, else: uri))
      {<<"xmlns:", prefix::binary>>, uri}, ns -> Map.put(ns, prefix, uri)
      _, ns -> ns
    end)
  end

  @doc "Resolves an element's local name and namespace."
  @spec qualified(binary(), map()) :: {binary(), binary() | nil | :unbound}
  def qualified(name, ns) do
    case :binary.split(name, ":") do
      [prefix, local] -> {local, Map.get(ns, prefix, :unbound)}
      [local] -> {local, Map.get(ns, "")}
    end
  end

  @doc "Inventories bounded SVG elements, document text and references."
  @spec read(
          binary(),
          binary(),
          list(),
          boolean(),
          binary(),
          list(),
          non_neg_integer(),
          boolean()
        ) :: map()
  def read(source, root, attrs, empty, rest, prolog, offset, limited) do
    state = %{
      source: source,
      nodes: [],
      stack: [],
      count: 0,
      attr_count: 0,
      events: 0,
      text_bytes: 0,
      texts: %{},
      spans: %{},
      refs: [],
      refs_left: @max_refs,
      comments: [],
      pis: [],
      warnings: if(limited, do: [:xml_size_limit], else: []),
      complete: false
    }

    state = add_node(state, root, attrs, empty, offset, byte_size(source) - byte_size(rest))
    state = walk(rest, state)
    summarize(state, prolog)
  end

  defp walk(_, %{events: events} = state) when events >= @max_events,
    do: warn(state, :event_limit)

  defp walk(_, %{count: count} = state) when count >= @max_nodes, do: warn(state, :element_limit)

  defp walk(_, %{attr_count: count} = state) when count >= @max_attrs,
    do: warn(state, :attribute_count_limit)

  defp walk(data, state) do
    offset = byte_size(state.source) - byte_size(data)
    state = %{state | events: state.events + 1}

    case SVGXML.next(data) do
      {:eof} -> finish(state)
      {:open, name, attrs, empty, rest} -> open(state, name, attrs, empty, offset, rest)
      {:close, name, rest} -> close(state, name, rest)
      {:text, text, rest} -> text(state, SVGXML.entities(text), offset, :text, rest)
      {:cdata, text, rest} -> text(state, text, offset, :cdata, rest)
      {:comment, value, rest} -> walk(rest, note(state, :comments, value))
      {:pi, value, rest} -> walk(rest, note(state, :pis, value))
      _ -> warn(state, :invalid_xml_token)
    end
  end

  defp open(%{stack: []} = state, _, _, _, _, _), do: warn(state, :multiple_root_elements)

  defp open(state, name, attrs, empty, offset, rest) do
    cond do
      length(state.stack) >= @max_depth ->
        warn(state, :depth_limit)

      state.attr_count + length(attrs) > @max_attrs ->
        warn(state, :attribute_count_limit)

      true ->
        finish = byte_size(state.source) - byte_size(rest)
        walk(rest, add_node(state, name, attrs, empty, offset, finish))
    end
  end

  defp add_node(state, name, attrs, empty, offset, finish) do
    parent = List.first(state.stack, %{id: nil, ns: %{}})
    ns = namespaces(parent.ns, attrs)
    {local, uri} = qualified(name, ns)

    node = %{
      index: state.count,
      parent: parent.id,
      depth: length(state.stack),
      name: name,
      local_name: local,
      namespace: uri,
      attributes: Map.new(attrs),
      attribute_order: Enum.map(attrs, &elem(&1, 0)),
      offset: offset
    }

    entry = %{
      id: node.index,
      name: name,
      ns: ns,
      offset: offset
    }

    state = %{
      state
      | nodes: [node | state.nodes],
        count: state.count + 1,
        attr_count: state.attr_count + length(attrs)
    }

    state = references(state, attrs, ns, node.index)

    if empty do
      span(state, entry, finish)
    else
      %{state | stack: [entry | state.stack]}
    end
  end

  defp close(%{stack: [%{name: name} = entry | tail]} = state, name, rest) do
    finish = byte_size(state.source) - byte_size(rest)
    walk(rest, span(%{state | stack: tail}, entry, finish))
  end

  defp close(state, _, _), do: warn(state, :mismatched_close_tag)

  defp span(state, entry, finish) do
    %{state | spans: Map.put(state.spans, entry.id, finish)}
  end

  defp text(%{stack: []} = state, value, _, _, rest) do
    if SVGXML.trim(value) == <<>>, do: walk(rest, state), else: warn(state, :text_outside_root)
  end

  defp text(state, value, offset, kind, rest) do
    size = byte_size(value)

    if state.text_bytes + size <= @max_text do
      id = hd(state.stack).id
      segment = %{offset: offset, kind: kind, value: value}
      texts = Map.update(state.texts, id, [segment], &[segment | &1])
      walk(rest, %{state | texts: texts, text_bytes: state.text_bytes + size})
    else
      walk(rest, warn_once(state, :text_limit))
    end
  end

  defp note(state, key, value) do
    if length(Map.fetch!(state, key)) < 128 and byte_size(value) <= 65_536 do
      id =
        case state.stack do
          [entry | _] -> entry.id
          _ -> nil
        end

      Map.update!(state, key, &[%{parent: id, value: value} | &1])
    else
      warn_once(state, :comment_or_pi_limit)
    end
  end

  defp references(state, attrs, ns, index) do
    Enum.reduce_while(attrs, state, fn
      _, %{refs_left: 0} = st ->
        {:halt, warn_once(st, :reference_limit)}

      {key, value}, st ->
        urls = if href?(key, ns), do: [value], else: urls(value)
        {:cont, add_refs(st, urls, key, index)}
    end)
  end

  defp href?("href", _), do: true

  defp href?(name, ns) do
    case :binary.split(name, ":") do
      [prefix, "href"] -> Map.get(ns, prefix) == @xlink_ns
      _ -> false
    end
  end

  defp urls(data) when byte_size(data) <= 65_536 do
    Regex.scan(@url, data, capture: :all_but_first)
    |> Enum.take(128)
    |> Enum.map(fn captures -> Enum.find(captures, "", &(&1 != "")) end)
  end

  defp urls(_), do: []

  defp add_refs(state, values, key, index) do
    refs = Enum.take(values, state.refs_left)
    entries = Enum.map(refs, &reference(&1, key, index))

    %{
      state
      | refs: Enum.reverse(entries, state.refs),
        refs_left: state.refs_left - length(entries)
    }
  end

  defp reference(value, key, index) do
    value = String.trim(value)

    kind =
      case value do
        <<"#", _::binary>> -> :fragment
        <<"data:", _::binary>> -> :embedded_data
        "" -> :empty
        _ -> :external_or_other
      end

    %{
      element: index,
      attribute: key,
      kind: kind,
      value: if(byte_size(value) <= 4096, do: value),
      byte_count: byte_size(value)
    }
  end

  defp finish(%{stack: []} = state), do: %{state | complete: true}
  defp finish(state), do: warn(state, :unclosed_elements)
  defp warn(state, warning), do: %{state | warnings: [warning | state.warnings]}

  defp warn_once(state, warning) do
    if warning in state.warnings, do: state, else: warn(state, warning)
  end

  defp summarize(state, prolog) do
    nodes =
      Enum.map(Enum.reverse(state.nodes), fn node ->
        segments = state.texts |> Map.get(node.index, []) |> Enum.reverse()
        text = segments |> Enum.map(& &1.value) |> IO.iodata_to_binary()

        Map.merge(node, %{
          text: text,
          text_segments: segments,
          end_offset: Map.get(state.spans, node.index)
        })
      end)

    root_ns = hd(nodes).namespace

    svg_nodes =
      Enum.filter(nodes, &(&1.namespace == @svg_ns or (root_ns == nil and &1.namespace == nil)))

    direct = Enum.filter(svg_nodes, &(&1.parent == 0))
    counts = Enum.frequencies_by(svg_nodes, & &1.local_name)
    refs = style_refs(state, svg_nodes)

    refs =
      if Enum.any?(prolog, &(&1.kind == :doctype)),
        do: warn_once(refs, :doctype_not_resolved),
        else: refs

    {blocks, omitted} = metadata_blocks(state.source, svg_nodes)
    refs = if omitted, do: warn_once(refs, :metadata_limit), else: refs

    %{
      root_attributes: hd(nodes).attributes,
      elements: nodes,
      element_count: length(nodes),
      svg_element_counts: counts,
      namespaces: namespace_inventory(nodes),
      title: description(direct, nodes, "title"),
      description: description(direct, nodes, "desc"),
      metadata_xml: blocks,
      metadata_fields: metadata_fields(nodes),
      references: Enum.reverse(refs.refs),
      comments: Enum.reverse(state.comments),
      processing_instructions: Enum.reverse(state.pis),
      prolog: prolog,
      complete: state.complete and :xml_size_limit not in state.warnings,
      warnings: Enum.reverse(refs.warnings),
      contains_script: Enum.any?(nodes, &(&1.local_name == "script")),
      contains_foreign_object: Map.has_key?(counts, "foreignObject"),
      event_handler_attribute_count: handler_count(nodes)
    }
  end

  defp style_refs(state, nodes) do
    Enum.reduce_while(nodes, state, fn
      _, %{refs_left: 0} = st ->
        {:halt, warn_once(st, :reference_limit)}

      %{local_name: "style", index: index, text: text}, st ->
        {:cont, add_refs(st, urls(text), "style-text", index)}

      _, st ->
        {:cont, st}
    end)
  end

  defp namespace_inventory(nodes) do
    for node <- nodes,
        {key, value} <- node.attributes,
        key == "xmlns" or String.starts_with?(key, "xmlns:"),
        uniq: true,
        do: {key, value}
  end

  defp description(direct, nodes, name) do
    case Enum.find(direct, &(&1.local_name == name)) do
      nil ->
        nil

      %{end_offset: nil} = node ->
        String.trim(node.text)

      node ->
        nodes
        |> Enum.filter(&(&1.offset >= node.offset and &1.offset < node.end_offset))
        |> Enum.flat_map(& &1.text_segments)
        |> Enum.sort_by(& &1.offset)
        |> Enum.map(& &1.value)
        |> IO.iodata_to_binary()
        |> String.trim()
    end
  end

  defp metadata_blocks(source, nodes) do
    {blocks, _, omitted} =
      nodes
      |> Enum.filter(&(&1.local_name == "metadata" and is_integer(&1.end_offset)))
      |> Enum.reduce({[], 4 * 1024 * 1024, false}, fn node, {acc, left, omitted} ->
        size = node.end_offset - node.offset

        if size <= min(left, 2 * 1024 * 1024) and size >= 0 do
          {[binary_part(source, node.offset, size) | acc], left - size, omitted}
        else
          {acc, left, true}
        end
      end)

    {Enum.reverse(blocks), omitted}
  end

  defp metadata_fields(nodes) do
    children = Enum.group_by(nodes, & &1.parent)

    nodes
    |> Enum.filter(
      &(&1.namespace in [
          "http://purl.org/dc/elements/1.1/",
          "http://purl.org/dc/terms/",
          "http://creativecommons.org/ns#"
        ])
    )
    |> Enum.take(128)
    |> Enum.group_by(& &1.local_name, fn node ->
      %{
        namespace: node.namespace,
        values: field_values(node, children, 64),
        attributes: node.attributes
      }
    end)
  end

  defp field_values(node, children, limit) do
    collect_values([node], children, [], limit)
  end

  defp collect_values(_, _, acc, 0), do: Enum.reverse(acc)
  defp collect_values([], _, acc, _), do: Enum.reverse(acc)

  defp collect_values([node | tail], children, acc, left) do
    text = String.trim(node.text)
    descendants = Map.get(children, node.index, [])

    if text != "" do
      collect_values(
        descendants ++ tail,
        children,
        [bounded_text(text) | acc],
        left - 1
      )
    else
      collect_values(descendants ++ tail, children, acc, left)
    end
  end

  defp bounded_text(text) do
    case :unicode.characters_to_binary(
           binary_part(text, 0, min(byte_size(text), 4096)),
           :utf8,
           :utf8
         ) do
      {:incomplete, valid, _} -> valid
      valid when is_binary(valid) -> valid
      _ -> ""
    end
  end

  defp handler_count(nodes) do
    Enum.sum(
      Enum.map(nodes, fn node ->
        Enum.count(node.attributes, fn {name, _} -> String.starts_with?(name, "on") end)
      end)
    )
  end
end
