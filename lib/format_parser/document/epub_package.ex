defmodule FormatParser.Document.EPUBPackage do
  @moduledoc """
  OPF 2/3 publication metadata and manifest/spine descriptors. Metadata
  refinements preserve their lexical property, scheme and reference;
  book content and media payloads are not read.
  """
  alias FormatParser.Document.{EPUBNavigation, EPUBPath, EPUBXML, OPCZIP}
  @opf "http://www.idpf.org/2007/opf"
  @dc "http://purl.org/dc/elements/1.1/"
  @xml "http://www.w3.org/XML/1998/namespace"
  @dc_fields ~w(title creator subject description publisher contributor date type format identifier source language relation coverage rights)
  @metadata_limit 1024
  @item_limit 4096

  @doc "Reads an OPF file, metadata entries, reading order and navigation descriptors."
  @spec read(map(), map()) :: {map(), map()}
  def read(zip, root) do
    before = zip.warnings

    initial = %{
      version: nil,
      root: false,
      attributes: %{},
      dc: [],
      meta: [],
      links: [],
      current: nil,
      manifest: [],
      manifest_count: 0,
      spine: [],
      spine_count: 0,
      spine_attributes: %{},
      guide: [],
      collections: [],
      bindings: [],
      metadata_count: 0
    }

    {value, zip} = EPUBXML.read(zip, root.part, initial, &event/2)
    zip = limits(value, root.part, zip)
    valid = value.root and is_binary(value.version)
    {value, zip} = resolve(value, root.part, zip)
    zip = if valid, do: zip, else: OPCZIP.warn(zip, {root.part, :invalid_opf_root})
    {Map.merge(value, %{rootfile: root, complete: valid and before == zip.warnings}), zip}
  end

  defp event({:start, [{"package", @opf}], attrs}, acc) do
    %{
      acc
      | root: true,
        version: attrs[{"version", nil}],
        attributes: %{
          unique_identifier: attrs[{"unique-identifier", nil}],
          language: attrs[{"lang", @xml}],
          direction: attrs[{"dir", nil}],
          prefix: attrs[{"prefix", nil}],
          id: attrs[{"id", nil}]
        }
    }
  end

  defp event({:start, [{name, @dc}, {"metadata", @opf}, {"package", @opf}], attrs}, acc)
       when name in @dc_fields,
       do: dc_start(name, attrs, acc)

  defp event(
         {:start, [{name, @dc}, {"dc-metadata", @opf}, {"metadata", @opf}, {"package", @opf}],
          attrs},
         acc
       )
       when name in @dc_fields,
       do: dc_start(name, attrs, acc)

  defp event({:start, [{"meta", @opf}, {"metadata", @opf}, {"package", @opf}], attrs}, acc),
    do: meta_start(attrs, acc)

  defp event(
         {:start, [{"meta", @opf}, {"x-metadata", @opf}, {"metadata", @opf}, {"package", @opf}],
          attrs},
         acc
       ),
       do: meta_start(attrs, acc)

  defp event({:text, [{name, ns} | _], text}, %{current: %{tag: {name, ns}} = current} = acc) do
    if byte_size(text) + byte_size(current.value) <= 16_384,
      do: %{acc | current: %{current | value: current.value <> text}},
      else: acc
  end

  defp event({:end, [tag | _]}, %{current: %{tag: tag} = current} = acc) do
    key = if elem(tag, 1) == @dc, do: :dc, else: :meta
    entry = current |> Map.delete(:tag) |> Map.update!(:value, &String.trim/1)

    %{
      Map.update!(acc, key, &take(&1, entry, @metadata_limit))
      | current: nil,
        metadata_count: acc.metadata_count + 1
    }
  end

  defp event({:start, [{"link", @opf}, {"metadata", @opf}, {"package", @opf}], attrs}, acc) do
    entry = %{
      href: attrs[{"href", nil}],
      rel: words(attrs[{"rel", nil}]),
      media_type: attrs[{"media-type", nil}],
      properties: words(attrs[{"properties", nil}]),
      refines: attrs[{"refines", nil}],
      id: attrs[{"id", nil}]
    }

    %{acc | links: take(acc.links, entry, @metadata_limit)}
  end

  defp event({:start, [{"item", @opf}, {"manifest", @opf}, {"package", @opf}], attrs}, acc) do
    item = %{
      id: attrs[{"id", nil}],
      href: attrs[{"href", nil}],
      media_type: attrs[{"media-type", nil}],
      properties: words(attrs[{"properties", nil}]),
      fallback: attrs[{"fallback", nil}],
      fallback_style: attrs[{"fallback-style", nil}],
      media_overlay: attrs[{"media-overlay", nil}],
      required_namespace: attrs[{"required-namespace", nil}],
      required_modules: attrs[{"required-modules", nil}]
    }

    %{
      acc
      | manifest:
          if(acc.manifest_count < @item_limit, do: [item | acc.manifest], else: acc.manifest),
        manifest_count: acc.manifest_count + 1
    }
  end

  defp event({:start, [{"spine", @opf}, {"package", @opf}], attrs}, acc),
    do: %{
      acc
      | spine_attributes: %{
          toc: attrs[{"toc", nil}],
          page_progression_direction: attrs[{"page-progression-direction", nil}],
          id: attrs[{"id", nil}]
        }
    }

  defp event({:start, [{"itemref", @opf}, {"spine", @opf}, {"package", @opf}], attrs}, acc) do
    ref = %{
      index: acc.spine_count + 1,
      idref: attrs[{"idref", nil}],
      id: attrs[{"id", nil}],
      linear: attrs[{"linear", nil}] != "no",
      properties: words(attrs[{"properties", nil}])
    }

    %{
      acc
      | spine: if(acc.spine_count < @item_limit, do: [ref | acc.spine], else: acc.spine),
        spine_count: acc.spine_count + 1
    }
  end

  defp event({:start, [{"reference", @opf}, {"guide", @opf}, {"package", @opf}], attrs}, acc),
    do: %{
      acc
      | guide:
          take(
            acc.guide,
            %{
              type: attrs[{"type", nil}],
              title: attrs[{"title", nil}],
              href: attrs[{"href", nil}]
            },
            512
          )
    }

  defp event({:start, [{"collection", @opf} | _], attrs}, acc),
    do: %{
      acc
      | collections:
          take(acc.collections, %{id: attrs[{"id", nil}], role: attrs[{"role", nil}]}, 512)
    }

  defp event({:start, [{"mediaType", @opf}, {"bindings", @opf} | _], attrs}, acc),
    do: %{
      acc
      | bindings:
          take(
            acc.bindings,
            %{media_type: attrs[{"media-type", nil}], handler: attrs[{"handler", nil}]},
            512
          )
    }

  defp event(_, acc), do: acc

  defp dc_start(name, attrs, acc) do
    entry = %{
      tag: {name, @dc},
      name: name,
      value: "",
      id: attrs[{"id", nil}],
      language: attrs[{"lang", @xml}],
      direction: attrs[{"dir", nil}],
      role: attrs[{"role", @opf}],
      file_as: attrs[{"file-as", @opf}],
      scheme: attrs[{"scheme", @opf}],
      event: attrs[{"event", @opf}]
    }

    %{acc | current: entry}
  end

  defp meta_start(attrs, acc) do
    entry = %{
      tag: {"meta", @opf},
      property: attrs[{"property", nil}],
      name: attrs[{"name", nil}],
      content: attrs[{"content", nil}],
      refines: attrs[{"refines", nil}],
      scheme: attrs[{"scheme", nil}],
      id: attrs[{"id", nil}],
      language: attrs[{"lang", @xml}],
      direction: attrs[{"dir", nil}],
      value: ""
    }

    %{acc | current: entry}
  end

  defp limits(acc, path, zip) do
    if acc.manifest_count > length(acc.manifest) or acc.spine_count > length(acc.spine) or
         acc.metadata_count > length(acc.dc) + length(acc.meta),
       do: OPCZIP.warn(zip, {path, :epub_descriptor_limit}),
       else: zip
  end

  defp resolve(acc, base, zip) do
    acc =
      reverse_lists(acc, [:dc, :meta, :manifest, :spine, :guide, :links, :collections, :bindings])

    manifest = Enum.map(acc.manifest, &Map.merge(&1, EPUBPath.reference(zip, &1.href, base)))
    index = Map.new(manifest, &{&1.id, &1})
    spine = Enum.map(acc.spine, &spine_item(&1, index))
    links = Enum.map(acc.links, &Map.merge(&1, EPUBPath.reference(zip, &1.href, base)))
    guide = Enum.map(acc.guide, &Map.merge(&1, EPUBPath.reference(zip, &1.href, base)))
    metadata = metadata(acc)
    cover = cover(manifest, acc.meta, index)
    nav = Enum.find(manifest, &("nav" in &1.properties))

    ncx =
      index[acc.spine_attributes[:toc]] ||
        Enum.find(manifest, &(&1.media_type == "application/x-dtbncx+xml"))

    {navigation, zip} = EPUBNavigation.read(zip, nav, ncx)
    zip = validate_references(zip, base, manifest, spine)
    result = Map.drop(acc, [:current, :dc, :meta, :root])

    {%{result | manifest: manifest, spine: spine, links: links, guide: guide}
     |> Map.merge(%{
       metadata: metadata,
       cover_image: cover,
       navigation: navigation,
       resources: resource_counts(manifest)
     }), zip}
  end

  defp validate_references(zip, base, manifest, spine) do
    missing = Enum.count(manifest, &(not &1.external and not &1.present))
    unresolved = Enum.count(spine, &(not &1.external and not &1.present))
    ids = Enum.map(manifest, & &1.id)

    zip =
      if missing > 0,
        do: OPCZIP.warn(zip, {base, :missing_manifest_resources, missing}),
        else: zip

    zip =
      if unresolved > 0,
        do: OPCZIP.warn(zip, {base, :unresolved_spine_items, unresolved}),
        else: zip

    if nil in ids or length(Enum.uniq(ids)) != length(ids),
      do: OPCZIP.warn(zip, {base, :invalid_manifest_ids}),
      else: zip
  end

  defp spine_item(ref, index) do
    item = index[ref.idref]

    Map.merge(ref, %{
      part: if(item, do: item.part),
      media_type: if(item, do: item.media_type),
      present: if(item, do: item.present, else: false),
      external: if(item, do: item.external, else: false)
    })
  end

  defp metadata(acc) do
    meta = Enum.map(acc.meta, &typed_meta/1)
    refinements = Enum.group_by(meta, & &1.refines)

    entries =
      Enum.map(acc.dc, fn entry ->
        related = if entry.id, do: Map.get(refinements, "#" <> entry.id, []), else: []
        enrich_entry(entry, related)
      end)

    grouped = Enum.group_by(entries, & &1.name)

    identifier =
      Enum.find(
        Map.get(grouped, "identifier", []),
        &(is_binary(&1.id) and &1.id == acc.attributes[:unique_identifier])
      )

    %{
      dc: grouped,
      meta: meta,
      unique_identifier: if(identifier, do: identifier.value),
      rendition_properties:
        Enum.filter(
          meta,
          &(is_binary(&1.property) and String.starts_with?(&1.property, "rendition:"))
        ),
      media_properties:
        Enum.filter(
          meta,
          &(is_binary(&1.property) and String.starts_with?(&1.property, "media:"))
        )
    }
  end

  defp enrich_entry(entry, related) do
    roles = Enum.filter(related, &(&1.property == "role")) |> Enum.map(& &1.value)
    roles = Enum.uniq(Enum.reject([entry.role | roles], &is_nil/1))
    value = Map.merge(entry, %{refinements: related, roles: roles})
    if entry.name == "date", do: Map.put(value, :parsed_date, date(entry.value)), else: value
  end

  defp typed_meta(%{property: "dcterms:modified", value: value} = entry),
    do: Map.put(entry, :parsed_date, date(value))

  defp typed_meta(entry), do: entry

  defp date(value) when byte_size(value) <= 64 do
    case DateTime.from_iso8601(value) do
      {:ok, dt, offset} ->
        %{utc: dt, offset_seconds: offset}

      _ ->
        case Date.from_iso8601(value) do
          {:ok, day} -> %{date: day}
          _ -> nil
        end
    end
  end

  defp date(_), do: nil

  defp cover(manifest, meta, index) do
    Enum.find(manifest, &("cover-image" in &1.properties)) ||
      Enum.find_value(meta, fn item -> if item.name == "cover", do: index[item.content] end)
  end

  defp resource_counts(manifest) do
    %{
      media_types: Enum.frequencies_by(manifest, &(&1.media_type || "unknown")),
      properties: manifest |> Enum.flat_map(& &1.properties) |> Enum.frequencies(),
      external_count: Enum.count(manifest, & &1.external),
      missing_count: Enum.count(manifest, &(not &1.external and not &1.present))
    }
  end

  defp words(nil), do: []
  defp words(value), do: value |> String.split() |> Enum.take(128)
  defp take(list, value, limit) when length(list) < limit, do: [value | list]
  defp take(list, _, _), do: list

  defp reverse_lists(value, keys),
    do: Enum.reduce(keys, value, &Map.update!(&2, &1, fn list -> Enum.reverse(list) end))
end
