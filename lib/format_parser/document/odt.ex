defmodule FormatParser.Document.ODT do
  @moduledoc """
  ODF text document metadata and bounded structural descriptors. Never
  returns body text, comments or revision content; no rendering, embedded
  extraction, macros, decryption or retrieval.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{EPUBPath, ODFMetadata, ODFPackage, ODFSettings, ODFStyles, OPCZIP}
  @office "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
  @text "urn:oasis:names:tc:opendocument:xmlns:text:1.0"
  @table "urn:oasis:names:tc:opendocument:xmlns:table:1.0"
  @draw "urn:oasis:names:tc:opendocument:xmlns:drawing:1.0"
  @style "urn:oasis:names:tc:opendocument:xmlns:style:1.0"
  @xlink "http://www.w3.org/1999/xlink"
  @counts %{
    @text => %{
      "p" => :paragraphs,
      "h" => :headings,
      "span" => :spans,
      "list" => :lists,
      "list-item" => :list_items,
      "list-header" => :list_headers,
      "section" => :sections,
      "a" => :hyperlinks,
      "bookmark" => :bookmarks,
      "bookmark-start" => :bookmark_starts,
      "reference-mark" => :reference_marks,
      "note" => :notes,
      "table-of-content" => :tables_of_contents,
      "alphabetical-index" => :alphabetical_indexes,
      "bibliography" => :bibliographies,
      "user-index" => :user_indexes,
      "soft-page-break" => :soft_page_breaks,
      "line-break" => :line_breaks,
      "change" => :change_markers,
      "change-start" => :change_starts,
      "change-end" => :change_ends,
      "changed-region" => :changed_regions,
      "insertion" => :insertions,
      "deletion" => :deletions,
      "format-change" => :format_changes,
      "tracked-changes" => :tracked_changes,
      "script" => :script_nodes,
      "execute-macro" => :macro_fields,
      "variable-set" => :variable_fields,
      "database-display" => :database_fields,
      "sequence" => :sequence_fields
    },
    @table => %{
      "table" => :tables,
      "table-row" => :table_rows,
      "table-column" => :table_columns,
      "table-cell" => :table_cells,
      "covered-table-cell" => :covered_table_cells
    },
    @draw => %{
      "frame" => :frames,
      "image" => :images,
      "object" => :objects,
      "object-ole" => :ole_objects,
      "plugin" => :plugins,
      "g" => :groups,
      "custom-shape" => :custom_shapes,
      "text-box" => :text_boxes
    },
    @office => %{"annotation" => :annotations, "annotation-end" => :annotation_ends}
  }

  @doc "Reads an ODT package and its root metadata, styles/settings and text structure."
  @spec parse(map(), binary()) :: Document.t()
  def parse(zip, mime) do
    {package, zip} = ODFPackage.read(zip, mime)
    {metadata, zip} = ODFMetadata.read(zip)
    {styles, zip} = ODFStyles.read(zip)
    {settings, zip} = ODFSettings.read(zip)
    {structure, zip} = ODFPackage.xml(zip, "content.xml", initial(), &event/2, true)

    zip =
      if structure.root and structure.body,
        do: zip,
        else: OPCZIP.warn(zip, :invalid_odt_content_root)

    structure = finish(structure, zip)

    %Document{
      format: :odt,
      intrinsics: %{
        mimetype: mime,
        version: structure.version || metadata.version || package.version,
        properties: metadata,
        page_count: metadata.statistics["page-count"],
        page_count_source:
          if(is_integer(metadata.statistics["page-count"]),
            do: :declared_statistics,
            else: :unknown
          ),
        structure: Map.drop(structure, [:styles, :root, :body]),
        automatic_styles: structure.styles,
        styles: styles,
        settings: settings,
        package: package,
        security: package.security,
        complete: zip.warnings == [] and structure.root and structure.body,
        warnings: Enum.reverse(zip.warnings)
      }
    }
  end

  defp initial,
    do: %{
      version: nil,
      root: false,
      body: false,
      counts: %{},
      styles: ODFStyles.initial(),
      style_usage: %{},
      heading_levels: %{},
      sections: [],
      tables: [],
      notes: [],
      annotations: [],
      changed_regions: [],
      references: [],
      list_depth: 0,
      tracked_changes_protected: false,
      scripts_present: false
    }

  defp event({:start, [{"document-content", @office}], attrs}, acc),
    do: %{acc | root: true, version: attrs[{"version", @office}]}

  defp event(
         {:start, [{"text", @office}, {"body", @office}, {"document-content", @office}], _},
         acc
       ),
       do: %{acc | body: true}

  defp event({:start, [{"scripts", @office} | _], _}, acc), do: %{acc | scripts_present: true}

  defp event({:start, [{name, ns} | path], attrs} = evt, acc) do
    acc = %{acc | styles: ODFStyles.event(evt, acc.styles)}

    if {"text", @office} in path and {"body", @office} in path do
      acc = increment(acc, get_in(@counts, [ns, name]))
      field(ns, name, path, attrs, acc)
    else
      acc
    end
  end

  defp event(evt, acc), do: %{acc | styles: ODFStyles.event(evt, acc.styles)}

  defp increment(acc, nil), do: acc
  defp increment(acc, key), do: update_in(acc, [:counts, key], fn n -> (n || 0) + 1 end)

  defp field(@text, "h", _, attrs, acc) do
    level = attrs[{"outline-level", @text}] || "1"
    acc = update_in(acc, [:heading_levels], &ODFStyles.histogram(&1, level))
    usage(acc, attrs, @text)
  end

  defp field(@text, "list", path, attrs, acc) do
    depth = Enum.count(path, &(&1 == {"list", @text})) + 1
    usage(%{acc | list_depth: max(depth, acc.list_depth)}, attrs, @text)
  end

  defp field(@text, "section", _, attrs, acc) do
    value = %{
      name: attrs[{"name", @text}],
      style: attrs[{"style-name", @text}],
      protected: attrs[{"protected", @text}] in ["true", "1"],
      display: attrs[{"display", @text}]
    }

    %{acc | sections: ODFPackage.take(acc.sections, value, 512)}
  end

  defp field(@text, "note", _, attrs, acc) do
    value = %{id: attrs[{"id", @text}], class: attrs[{"note-class", @text}]}
    %{acc | notes: ODFPackage.take(acc.notes, value, 1024)}
  end

  defp field(@office, "annotation", _, attrs, acc),
    do: %{
      acc
      | annotations:
          ODFPackage.take(
            acc.annotations,
            %{name: attrs[{"name", @office}] || attrs[{"name", @draw}]},
            1024
          )
    }

  defp field(@text, "changed-region", _, attrs, acc),
    do: %{
      acc
      | changed_regions:
          ODFPackage.take(
            acc.changed_regions,
            %{id: attrs[{"id", @text}] || attrs[{"id", "http://www.w3.org/XML/1998/namespace"}]},
            1024
          )
    }

  defp field(@text, "tracked-changes", _, attrs, acc),
    do: %{acc | tracked_changes_protected: Map.has_key?(attrs, {"protection-key", @text})}

  defp field(@table, "table", _, attrs, acc) do
    value = %{
      name: attrs[{"name", @table}],
      style: attrs[{"style-name", @table}],
      protected: attrs[{"protected", @table}] in ["true", "1"]
    }

    %{acc | tables: ODFPackage.take(acc.tables, value, 1024)}
  end

  defp field(ns, name, _, attrs, acc)
       when (ns == @text and name in ["a", "section-source"]) or
              (ns == @draw and name in ["image", "object", "object-ole", "plugin", "a"]) do
    value = %{kind: name, href: attrs[{"href", @xlink}], link_type: attrs[{"type", @xlink}]}

    if is_binary(value.href),
      do: %{acc | references: ODFPackage.take(acc.references, value, 2048)},
      else: acc
  end

  defp field(ns, name, _, attrs, acc)
       when (ns == @text and name in ["p", "span", "list-item"]) or
              (ns == @table and name in ["table-row", "table-column", "table-cell"]) or
              (ns == @draw and name in ["frame", "custom-shape"]),
       do: usage(acc, attrs, ns)

  defp field(_, _, _, _, acc), do: acc

  defp usage(acc, attrs, ns) do
    key = attrs[{"style-name", ns}] || attrs[{"style-name", @style}]
    update_in(acc, [:style_usage], &ODFStyles.histogram(&1, key))
  end

  defp finish(value, zip) do
    result =
      Enum.reduce(
        [:sections, :tables, :notes, :annotations, :changed_regions],
        value,
        &Map.update!(&2, &1, fn values -> Enum.reverse(values) end)
      )

    result = Map.update!(result, :styles, &ODFStyles.finish/1)

    Map.update!(result, :references, fn refs ->
      refs
      |> Enum.reverse()
      |> Enum.map(&Map.merge(&1, ODFPackage.reference(zip, &1.href)))
    end)
  end
end
