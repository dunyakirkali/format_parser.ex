defmodule FormatParser.Document.XLSXStructure do
  @moduledoc """
  Workbook, styles, shared-string and workbook-related metadata. Never retains
  cell/shared-string values, defined-name formulas, connection credentials or
  protection hashes. Counts reflect markup, not calculation or rendering.
  """
  alias FormatParser.Document.{OPC, OPCZIP}

  @sheet [
    "http://schemas.openxmlformats.org/spreadsheetml/2006/main",
    "http://purl.oclc.org/ooxml/spreadsheetml/main"
  ]
  @rel [
    "http://schemas.openxmlformats.org/officeDocument/2006/relationships",
    "http://purl.oclc.org/ooxml/officeDocument/relationships"
  ]
  @workbook_fields ["workbookPr", "fileVersion", "calcPr", "workbookProtection", "fileSharing"]
  @protection ["lockStructure", "lockWindows", "lockRevision", "readOnlyRecommended", "userName"]
  @style_groups %{
    "numFmts" => "numFmt",
    "fonts" => "font",
    "fills" => "fill",
    "borders" => "border",
    "cellStyleXfs" => "xf",
    "cellXfs" => "xf",
    "cellStyles" => "cellStyle",
    "dxfs" => "dxf",
    "tableStyles" => "tableStyle"
  }

  @doc "Reads workbook properties, ordered sheet descriptors, defined-name descriptors and counts."
  @spec workbook(map(), binary(), list()) :: {map(), map()}
  def workbook(zip, main, rels) do
    initial = %{
      root_namespace: nil,
      settings: %{},
      sheets: [],
      sheet_count: 0,
      defined_names: [],
      defined_name_count: 0,
      views: [],
      pivot_caches: [],
      external_reference_count: 0
    }

    {value, zip} = OPC.xml(zip, main, initial, &workbook_event/2)
    sheets = value.sheets |> Enum.reverse() |> Enum.map(&sheet_target(&1, rels))

    zip =
      if value.sheet_count > length(sheets), do: OPCZIP.warn(zip, {main, :sheet_limit}), else: zip

    result = %{
      value
      | sheets: sheets,
        defined_names: Enum.reverse(value.defined_names),
        views: Enum.reverse(value.views),
        pivot_caches: Enum.reverse(value.pivot_caches)
    }

    {result, zip}
  end

  defp workbook_event({:start, [{"workbook", ns}], _}, acc) when ns in @sheet,
    do: %{acc | root_namespace: ns}

  defp workbook_event({:start, [{name, ns}, {"workbook", ns}], attrs}, acc)
       when ns in @sheet and name in @workbook_fields do
    values = plain(attrs)

    values =
      if name in ["workbookProtection", "fileSharing"],
        do: Map.take(values, @protection),
        else: values

    put_in(acc, [:settings, name], values)
  end

  defp workbook_event({:start, [{"sheet", ns}, {"sheets", ns}, {"workbook", ns}], attrs}, acc)
       when ns in @sheet do
    sheet = %{
      name: attrs[{"name", nil}],
      sheet_id: integer(attrs[{"sheetId", nil}]),
      visibility: attrs[{"state", nil}] || "visible",
      relationship_id: relationship_id(attrs),
      index: acc.sheet_count + 1
    }

    %{acc | sheets: take(acc.sheets, sheet, 512), sheet_count: acc.sheet_count + 1}
  end

  defp workbook_event(
         {:start, [{"definedName", ns}, {"definedNames", ns}, {"workbook", ns}], attrs},
         acc
       )
       when ns in @sheet do
    descriptor =
      plain(attrs)
      |> Map.take(
        ~w(name localSheetId hidden function vbProcedure xlm functionGroupId shortcutKey publishToServer workbookParameter)
      )

    %{
      acc
      | defined_names: take(acc.defined_names, descriptor, 1024),
        defined_name_count: acc.defined_name_count + 1
    }
  end

  defp workbook_event(
         {:start, [{"workbookView", ns}, {"bookViews", ns}, {"workbook", ns}], attrs},
         acc
       )
       when ns in @sheet,
       do: %{acc | views: take(acc.views, plain(attrs), 64)}

  defp workbook_event(
         {:start, [{"pivotCache", ns}, {"pivotCaches", ns}, {"workbook", ns}], attrs},
         acc
       )
       when ns in @sheet,
       do: %{
         acc
         | pivot_caches:
             take(
               acc.pivot_caches,
               %{
                 cache_id: integer(attrs[{"cacheId", nil}]),
                 relationship_id: relationship_id(attrs)
               },
               512
             )
       }

  defp workbook_event(
         {:start, [{"externalReference", ns}, {"externalReferences", ns}, {"workbook", ns}], _},
         acc
       )
       when ns in @sheet,
       do: Map.update!(acc, :external_reference_count, &(&1 + 1))

  defp workbook_event(_, acc), do: acc

  defp sheet_target(sheet, rels) do
    rel = Enum.find(rels, &(&1.id == sheet.relationship_id))
    kind = if rel, do: sheet_kind(rel.type)

    Map.merge(sheet, %{
      part: if(rel && rel.present && kind, do: rel.part),
      type: kind,
      relationship: rel
    })
  end

  defp sheet_kind(type) do
    Enum.find(
      ["worksheet", "chartsheet", "dialogsheet", "macrosheet", "intlMacrosheet"],
      &OPC.relationship_type?(type, &1)
    )
  end

  @doc "Reads style declarations/counts and number-format descriptors."
  @spec styles(map(), list()) :: {map() | nil, map()}
  def styles(zip, rels) do
    {value, zip} =
      optional(
        zip,
        rels,
        "styles",
        %{groups: %{}, num_formats: [], cell_formats: [], named_styles: []},
        &style_event/2
      )

    if value do
      {Enum.reduce(
         [:num_formats, :cell_formats, :named_styles],
         value,
         &Map.update!(&2, &1, fn entries -> Enum.reverse(entries) end)
       ), zip}
    else
      {nil, zip}
    end
  end

  defp style_event({:start, [{group, ns}, {"styleSheet", ns}], attrs}, acc)
       when ns in @sheet and is_map_key(@style_groups, group) do
    put_in(acc, [:groups, group], %{
      declared_count: integer(attrs[{"count", nil}]),
      observed_count: 0
    })
  end

  defp style_event({:start, [{name, ns}, {group, ns}, {"styleSheet", ns}], attrs}, acc)
       when ns in @sheet and is_map_key(@style_groups, group) do
    if @style_groups[group] == name and Map.has_key?(acc.groups, group) do
      acc = update_in(acc, [:groups, group, :observed_count], &(&1 + 1))
      style_descriptor(group, attrs, acc)
    else
      acc
    end
  end

  defp style_event(_, acc), do: acc

  defp style_descriptor("numFmts", attrs, acc) do
    value = %{id: integer(attrs[{"numFmtId", nil}]), format_code: attrs[{"formatCode", nil}]}
    %{acc | num_formats: take(acc.num_formats, value, 2048)}
  end

  defp style_descriptor("cellXfs", attrs, acc) do
    value =
      Map.take(
        plain(attrs),
        ~w(numFmtId fontId fillId borderId xfId applyNumberFormat applyFont applyFill applyBorder applyAlignment applyProtection)
      )

    %{acc | cell_formats: take(acc.cell_formats, value, 4096)}
  end

  defp style_descriptor("cellStyles", attrs, acc) do
    value = Map.take(plain(attrs), ~w(name xfId builtinId customBuiltin hidden iLevel))
    %{acc | named_styles: take(acc.named_styles, value, 1024)}
  end

  defp style_descriptor(_, _, acc), do: acc

  @doc "Reads declared and observed shared-string counts without returning string contents."
  @spec shared_strings(map(), list()) :: {map() | nil, map()}
  def shared_strings(zip, rels) do
    optional(
      zip,
      rels,
      "sharedStrings",
      %{declared_count: nil, declared_unique_count: nil, observed_unique_count: 0},
      &strings_event/2
    )
  end

  defp strings_event({:start, [{"sst", ns}], attrs}, acc) when ns in @sheet,
    do: %{
      acc
      | declared_count: integer(attrs[{"count", nil}]),
        declared_unique_count: integer(attrs[{"uniqueCount", nil}])
    }

  defp strings_event({:start, [{"si", ns}, {"sst", ns}], _}, acc) when ns in @sheet,
    do: Map.update!(acc, :observed_unique_count, &(&1 + 1))

  defp strings_event(_, acc), do: acc

  @doc "Reads descriptors of workbook-level external links, connections and pivot cache parts."
  @spec related_parts(map(), list()) :: {map(), map()}
  def related_parts(zip, rels) do
    Enum.reduce(
      ["externalLink", "connections", "pivotCacheDefinition", "calcChain"],
      {%{}, zip},
      fn kind, {acc, state} ->
        candidates =
          Enum.filter(rels, &(&1.present and OPC.relationship_type?(&1.type, kind)))
          |> Enum.take(128)

        {parts, state} =
          Enum.map_reduce(candidates, state, fn rel, s ->
            {value, s} = OPC.xml(s, rel.part, %{attributes: %{}, counts: %{}}, &related_event/2)
            {relationships, s} = OPC.relationships(s, rel.part)
            {Map.merge(value, %{part: rel.part, relationships: relationships}), s}
          end)

        {Map.put(acc, kind, parts), state}
      end
    )
  end

  defp related_event({:start, [{name, ns}], attrs}, acc)
       when ns in @sheet and
              name in ["externalLink", "connections", "pivotCacheDefinition", "calcChain"],
       do: %{
         acc
         | attributes:
             Map.take(
               plain(attrs),
               ~w(recordCount refreshOnLoad createdVersion refreshedVersion minRefreshableVersion saveData cacheId)
             )
       }

  defp related_event({:start, [{name, ns} | _], _}, acc)
       when ns in @sheet and
              name in [
                "connection",
                "externalBook",
                "ddeLink",
                "oleLink",
                "externalSheetName",
                "sheetName",
                "definedName",
                "cacheField",
                "c"
              ],
       do: update_in(acc, [:counts, name], fn n -> (n || 0) + 1 end)

  defp related_event(_, acc), do: acc

  defp optional(zip, rels, type, initial, reducer) do
    case OPC.related(rels, type) do
      nil -> {nil, zip}
      part -> OPC.xml(zip, part, initial, reducer)
    end
  end

  @doc "Returns unqualified XML attributes as lexical strings."
  @spec plain(map()) :: map()
  def plain(attrs), do: Map.new(for {{name, nil}, value} <- attrs, do: {name, value})

  @doc "Extracts a Strict or Transitional relationship ID."
  @spec relationship_id(map()) :: binary() | nil
  def relationship_id(attrs), do: Enum.find_value(@rel, &attrs[{"id", &1}])

  @doc "Parses a bounded lexical integer."
  @spec integer(term()) :: integer() | nil
  def integer(value) when is_binary(value) and byte_size(value) <= 32 do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  def integer(_), do: nil

  @doc "Prepends values only up to the supplied descriptor limit."
  @spec take(list(), term(), non_neg_integer()) :: list()
  def take(list, val, limit) when length(list) < limit, do: [val | list]
  def take(list, _, _), do: list
end
