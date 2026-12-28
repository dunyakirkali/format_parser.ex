defmodule FormatParser.Document.EPUBNavigation do
  @moduledoc """
  EPUB 3 XHTML navigation and EPUB 2 NCX structural inventories. Counts
  navigation entries, depth and links without returning labels or book text.
  No linked resources are opened.
  """
  alias FormatParser.Document.{EPUBPath, EPUBXML, OPCZIP}
  @html "http://www.w3.org/1999/xhtml"
  @epub "http://www.idpf.org/2007/ops"
  @ncx "http://www.daisy.org/z3986/2005/ncx/"
  @limit 4096

  @doc "Reads locally present navigation documents selected by the OPF manifest/spine."
  @spec read(map(), map() | nil, map() | nil) :: {map(), map()}
  def read(zip, nav, ncx) do
    {nav, zip} = navigation(zip, nav, :nav)
    {ncx, zip} = navigation(zip, ncx, :ncx)
    {%{nav: nav, ncx: ncx}, zip}
  end

  defp navigation(zip, nil, _), do: {nil, zip}

  defp navigation(zip, %{present: true, part: part}, :nav) do
    initial = %{root: false, groups: [], current: nil, group_count: 0}
    {value, zip} = EPUBXML.read(zip, part, initial, &nav_event/2, :nav)
    groups = value.groups |> Enum.reverse() |> Enum.map(&resolve_group(&1, zip, part))
    zip = if value.root, do: zip, else: OPCZIP.warn(zip, {part, :invalid_nav_root})

    truncated =
      value.group_count > length(groups) or Enum.any?(groups, &(&1.link_count > length(&1.links)))

    zip = if truncated, do: OPCZIP.warn(zip, {part, :navigation_limit}), else: zip
    {%{part: part, group_count: value.group_count, groups: groups}, zip}
  end

  defp navigation(zip, %{present: true, part: part}, :ncx) do
    initial = %{
      root: false,
      head: %{},
      stack: [],
      entries: [],
      counts: %{},
      count: 0,
      max_depth: 0
    }

    {value, zip} = EPUBXML.read(zip, part, initial, &ncx_event/2, :ncx)

    entries =
      value.entries
      |> Enum.sort_by(& &1.index)
      |> Enum.map(&Map.merge(&1, EPUBPath.reference(zip, &1.href, part)))

    zip = if value.root, do: zip, else: OPCZIP.warn(zip, {part, :invalid_ncx_root})

    zip =
      if value.count > length(entries), do: OPCZIP.warn(zip, {part, :navigation_limit}), else: zip

    {%{
       part: part,
       head: value.head,
       counts: value.counts,
       max_depth: value.max_depth,
       entries: entries
     }, zip}
  end

  defp navigation(zip, item, _),
    do:
      {%{part: item.part, available: false},
       OPCZIP.warn(zip, {item.href, :unavailable_navigation})}

  defp nav_event({:start, [{"html", @html}], _}, acc), do: %{acc | root: true}

  defp nav_event({:start, [{"nav", @html} | _], attrs}, acc) do
    group = %{
      types: words(attrs[{"type", @epub}]),
      id: attrs[{"id", nil}],
      links: [],
      link_count: 0,
      item_count: 0,
      max_depth: 0
    }

    %{acc | current: group, group_count: acc.group_count + 1}
  end

  defp nav_event({:start, [{"li", @html} | path], _}, %{current: group} = acc)
       when is_map(group) do
    depth = Enum.count(path, &(&1 == {"ol", @html}))

    %{
      acc
      | current: %{
          group
          | item_count: group.item_count + 1,
            max_depth: max(depth, group.max_depth)
        }
    }
  end

  defp nav_event({:start, [{"a", @html} | path], attrs}, %{current: group} = acc)
       when is_map(group) do
    link = %{
      href: attrs[{"href", nil}],
      types: words(attrs[{"type", @epub}]),
      depth: Enum.count(path, &(&1 == {"ol", @html}))
    }

    %{
      acc
      | current: %{
          group
          | links: if(group.link_count < @limit, do: [link | group.links], else: group.links),
            link_count: group.link_count + 1
        }
    }
  end

  defp nav_event({:end, [{"nav", @html} | _]}, %{current: group} = acc) when is_map(group),
    do: %{acc | current: nil, groups: take(acc.groups, group, 64)}

  defp nav_event(_, acc), do: acc

  defp resolve_group(group, zip, part),
    do: %{
      group
      | links:
          group.links
          |> Enum.reverse()
          |> Enum.map(&Map.merge(&1, EPUBPath.reference(zip, &1.href, part)))
    }

  defp ncx_event({:start, [{"ncx", @ncx}], _}, acc), do: %{acc | root: true}

  defp ncx_event({:start, [{"meta", @ncx}, {"head", @ncx} | _], attrs}, acc) do
    name = attrs[{"name", nil}]

    if name in ["dtb:uid", "dtb:depth", "dtb:totalPageCount", "dtb:maxPageNumber"],
      do: put_in(acc, [:head, name], attrs[{"content", nil}]),
      else: acc
  end

  defp ncx_event({:start, [{name, @ncx} | _], attrs}, acc)
       when name in ["navPoint", "pageTarget", "navTarget"] do
    depth = length(acc.stack) + 1

    entry = %{
      index: acc.count + 1,
      kind: name,
      id: attrs[{"id", nil}],
      play_order: attrs[{"playOrder", nil}],
      type: attrs[{"type", nil}],
      value: attrs[{"value", nil}],
      class: attrs[{"class", nil}],
      href: nil,
      depth: depth
    }

    %{
      acc
      | stack: [entry | acc.stack],
        count: acc.count + 1,
        max_depth: max(depth, acc.max_depth),
        counts: Map.update(acc.counts, name, 1, &(&1 + 1))
    }
  end

  defp ncx_event({:start, [{"content", @ncx} | _], attrs}, %{stack: [entry | tail]} = acc),
    do: %{acc | stack: [%{entry | href: attrs[{"src", nil}]} | tail]}

  defp ncx_event({:end, [{name, @ncx} | _]}, %{stack: [%{kind: name} = entry | tail]} = acc),
    do: %{acc | stack: tail, entries: take(acc.entries, entry, @limit)}

  defp ncx_event(_, acc), do: acc

  defp words(nil), do: []
  defp words(value), do: value |> String.split() |> Enum.take(64)
  defp take(list, v, n) when length(list) < n, do: [v | list]
  defp take(list, _, _), do: list
end
