defmodule FormatParser.Document.ODS do
  @moduledoc """
  ODF spreadsheet metadata via shared package, root properties, styles and
  settings. Ordered sheets and structural descriptors only; no cell values,
  formula evaluation, external retrieval, macros or embedded payloads.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{ODFMetadata, ODFPackage, ODFSettings, ODFStyles, ODSSheet, OPCZIP}
  @office "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
  @table "urn:oasis:names:tc:opendocument:xmlns:table:1.0"
  @xlink "http://www.w3.org/1999/xlink"
  @max_sheets 512

  @doc "Reads an ODS package and workbook/sheet structural metadata."
  @spec parse(map(), binary()) :: Document.t()
  def parse(zip, mime) do
    {package, zip} = ODFPackage.read(zip, mime)
    {metadata, zip} = ODFMetadata.read(zip)
    {styles, zip} = ODFStyles.read(zip)
    {settings, zip} = ODFSettings.read(zip)
    {value, zip} = ODFPackage.xml(zip, "content.xml", initial(), &event/2, true)
    zip = validate(zip, value)
    automatic = ODFStyles.finish(value.styles)
    visibility = visibility(styles, automatic, value.sheets)
    sheets = value.sheets |> Enum.reverse() |> Enum.map(&ODSSheet.finish(&1, zip, visibility))
    structure = finish(value, zip)

    %Document{
      format: :ods,
      intrinsics: %{
        mimetype: mime,
        version: value.version || metadata.version || package.version,
        properties: metadata,
        sheet_count: value.sheet_count,
        hidden_sheet_count: Enum.count(sheets, & &1.hidden),
        sheets: sheets,
        workbook: structure,
        automatic_styles: automatic,
        styles: styles,
        settings: settings,
        package: package,
        security: package.security,
        complete: zip.warnings == [] and value.root and value.body,
        warnings: Enum.reverse(zip.warnings)
      }
    }
  end

  defp visibility(styles, automatic, sheets) do
    direct = Map.merge(styles.table_visibility, automatic.table_visibility)

    parents =
      (styles.styles ++ automatic.styles)
      |> Enum.filter(&(&1["family"] == "table"))
      |> Map.new(&{&1["name"], &1["parent-style-name"]})

    Map.new(sheets, fn sheet -> {sheet.style, hidden(sheet.style, direct, parents, 16)} end)
  end

  defp hidden(_, _, _, 0), do: false
  defp hidden(nil, _, _, _), do: false

  defp hidden(name, direct, parents, remaining) do
    case Map.fetch(direct, name) do
      {:ok, value} -> value
      :error -> hidden(parents[name], direct, parents, remaining - 1)
    end
  end

  defp initial,
    do: %{
      version: nil,
      root: false,
      body: false,
      styles: ODFStyles.initial(),
      sheet_count: 0,
      sheets: [],
      current_sheet: nil,
      structure_protected: false,
      protection_key_present: false,
      named_ranges: [],
      named_range_count: 0,
      validations: [],
      validation_count: 0,
      database_ranges: [],
      database_range_count: 0,
      pivots: [],
      pivot_count: 0,
      current_pivot: nil,
      counts: %{},
      references: [],
      scripts_container_present: false
    }

  defp event({:start, [{"document-content", @office}], attrs}, acc),
    do: %{acc | root: true, version: attrs[{"version", @office}]}

  defp event(
         {:start, [{"spreadsheet", @office}, {"body", @office}, {"document-content", @office}],
          attrs},
         acc
       ),
       do: %{
         acc
         | body: true,
           structure_protected: attrs[{"structure-protected", @table}] in ["true", "1"],
           protection_key_present: Map.has_key?(attrs, {"protection-key", @table})
       }

  defp event({:start, [{"scripts", @office} | _], _}, acc),
    do: %{acc | scripts_container_present: true}

  defp event(
         {:start, [{"table", @table}, {"spreadsheet", @office}, {"body", @office} | _], attrs},
         acc
       ) do
    count = acc.sheet_count + 1
    current = if count <= @max_sheets, do: ODSSheet.new(attrs, count)
    %{acc | current_sheet: current, sheet_count: count}
  end

  defp event(
         {:end, [{"table", @table}, {"spreadsheet", @office}, {"body", @office} | _]},
         %{current_sheet: sheet} = acc
       )
       when is_map(sheet),
       do: %{acc | current_sheet: nil, sheets: [sheet | acc.sheets]}

  defp event(evt, %{current_sheet: sheet} = acc) when is_map(sheet),
    do: %{acc | current_sheet: ODSSheet.event(evt, sheet)}

  defp event(
         {:start, [{name, @table}, {"named-expressions", @table}, {"spreadsheet", @office} | _],
          attrs},
         acc
       )
       when name in ["named-range", "named-expression"] do
    %{
      acc
      | named_ranges: ODFPackage.take(acc.named_ranges, ODSSheet.named(name, attrs), 2048),
        named_range_count: acc.named_range_count + 1
    }
  end

  defp event(
         {:start, [{"content-validation", @table}, {"content-validations", @table} | _], attrs},
         acc
       ) do
    value =
      ODFPackage.attributes(attrs, @table)
      |> Map.take(~w(name base-cell-address allow-empty-cell display-list))

    %{
      acc
      | validations: ODFPackage.take(acc.validations, value, 1024),
        validation_count: acc.validation_count + 1
    }
  end

  defp event({:start, [{"database-range", @table}, {"database-ranges", @table} | _], attrs}, acc) do
    value =
      ODFPackage.attributes(attrs, @table)
      |> Map.take(
        ~w(name target-range-address display-filter-buttons contains-header on-update-keep-styles refresh-delay)
      )

    %{
      acc
      | database_ranges: ODFPackage.take(acc.database_ranges, value, 1024),
        database_range_count: acc.database_range_count + 1
    }
  end

  defp event(
         {:start, [{"data-pilot-table", @table}, {"data-pilot-tables", @table} | _], attrs},
         acc
       ) do
    value = %{
      attributes:
        ODFPackage.attributes(attrs, @table)
        |> Map.take(
          ~w(name target-range-address buttons show-filter-button identify-categories ignore-empty-rows)
        ),
      fields: %{},
      source_range: nil,
      source_kind: nil
    }

    %{acc | current_pivot: value, pivot_count: acc.pivot_count + 1}
  end

  defp event({:start, [{"data-pilot-field", @table} | _], attrs}, %{current_pivot: pivot} = acc)
       when is_map(pivot),
       do: %{
         acc
         | current_pivot:
             Map.update!(
               pivot,
               :fields,
               &ODFStyles.histogram(&1, attrs[{"orientation", @table}] || "unknown")
             )
       }

  defp event({:start, [{name, @table} | _], attrs}, %{current_pivot: pivot} = acc)
       when is_map(pivot) and
              name in [
                "source-cell-range",
                "source-service",
                "database-source-sql",
                "database-source-table",
                "database-source-query"
              ] do
    range = if name == "source-cell-range", do: attrs[{"cell-range-address", @table}]
    %{acc | current_pivot: %{pivot | source_range: range, source_kind: name}}
  end

  defp event({:end, [{"data-pilot-table", @table} | _]}, %{current_pivot: pivot} = acc)
       when is_map(pivot),
       do: %{acc | current_pivot: nil, pivots: ODFPackage.take(acc.pivots, pivot, 512)}

  defp event({:start, [{name, @table} | path], attrs}, acc) do
    if {"spreadsheet", @office} in path do
      workbook_field(name, attrs, acc)
    else
      acc
    end
  end

  defp event(evt, acc), do: %{acc | styles: ODFStyles.event(evt, acc.styles)}

  defp workbook_field(name, attrs, acc) when name in ["table-source", "external-range-source"] do
    href = attrs[{"href", @xlink}]

    if is_binary(href),
      do: %{acc | references: ODFPackage.take(acc.references, %{kind: name, href: href}, 1024)},
      else: acc
  end

  defp workbook_field(name, _, acc)
       when name in [
              "database-source-sql",
              "database-source-table",
              "database-source-query",
              "dde-link",
              "dde-source",
              "filter",
              "filter-condition",
              "sort",
              "sort-by",
              "tracked-changes",
              "cell-content-change",
              "insertion",
              "deletion",
              "movement",
              "calculation-settings",
              "iteration"
            ],
       do: update_in(acc, [:counts, name], fn n -> (n || 0) + 1 end)

  defp workbook_field(_, _, acc), do: acc

  defp validate(zip, value) do
    zip = if value.root and value.body, do: zip, else: OPCZIP.warn(zip, :invalid_ods_content_root)

    zip =
      if value.sheet_count > length(value.sheets), do: OPCZIP.warn(zip, :sheet_limit), else: zip

    zip =
      if Enum.any?(value.sheets, &(&1.invalid_repeats > 0)),
        do: OPCZIP.warn(zip, :invalid_or_clipped_sheet_repeats),
        else: zip

    if value.named_range_count > length(value.named_ranges) or
         value.validation_count > length(value.validations) or
         value.database_range_count > length(value.database_ranges) or
         value.pivot_count > length(value.pivots),
       do: OPCZIP.warn(zip, :workbook_descriptor_limit),
       else: zip
  end

  defp finish(value, zip) do
    result = Map.drop(value, [:root, :body, :styles, :current_sheet, :sheets, :current_pivot])

    result =
      Enum.reduce(
        [:named_ranges, :validations, :database_ranges, :pivots],
        result,
        &Map.update!(&2, &1, fn values -> Enum.reverse(values) end)
      )

    Map.update!(result, :references, fn refs ->
      refs |> Enum.reverse() |> Enum.map(&Map.merge(&1, ODFPackage.reference(zip, &1.href)))
    end)
  end
end
