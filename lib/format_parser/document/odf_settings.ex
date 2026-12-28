defmodule FormatParser.Document.ODFSettings do
  @moduledoc """
  Shared ODF settings inventories and an allowlist of harmless layout/display
  options. Does not expose connection or printer details, protection keys,
  arbitrary configuration values or scripts.
  """
  alias FormatParser.Document.{ODFMetadata, ODFPackage}
  @office "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
  @config "urn:oasis:names:tc:opendocument:xmlns:config:1.0"
  @allow ~w(ZoomValue ZoomType ViewAreaTop ViewAreaLeft ViewAreaWidth ViewAreaHeight ShowRulers ShowHorizontalRuler ShowVerticalRuler ShowNonprintingCharacters ShowTabs ShowSpaces ShowParagraphEnd ShowSoftHyphens ShowHiddenText ShowHiddenParagraphs ShowDrawings ShowGraphics ShowTables ShowAnnotations ShowFieldShadings ShowOnlineLayout PrintAnnotationMode PrintGraphics PrintDrawings PrintTables PrintPageBackground PrintLeftPages PrintRightPages PrintReversed TabStop PrinterIndependentLayout UseFormerLineSpacing UseFormerObjectPositioning UseFormerTextWrapping AddParaTableSpacing AddParaTableSpacingAtStart AlignTabStopPosition ShowGrid ShowZeroValues ShowFormula ShowPageBreaks ShowHeaders HorizontalSplitMode VerticalSplitMode HorizontalSplitPosition VerticalSplitPosition PositionLeft PositionTop CursorPositionX CursorPositionY)
  @doc "Reads setting groups, item count and selected inert values from root settings.xml."
  @spec read(map(), [binary()]) :: {map(), map()}
  def read(zip, extra_allow \\ []) do
    init = %{
      version: nil,
      groups: [],
      item_count: 0,
      values: %{},
      current: nil,
      allow: @allow ++ extra_allow
    }

    {value, zip} = ODFPackage.xml(zip, "settings.xml", init, &event/2)
    {value |> Map.drop([:current, :allow]) |> Map.update!(:groups, &Enum.reverse/1), zip}
  end

  defp event({:start, [{"document-settings", @office}], attrs}, acc),
    do: %{acc | version: attrs[{"version", @office}]}

  defp event({:start, [{name, @config} | _], attrs}, acc)
       when name in ["config-item-set", "config-item-map-indexed", "config-item-map-named"] do
    value = %{kind: name, name: attrs[{"name", @config}]}
    %{acc | groups: ODFPackage.take(acc.groups, value, 512)}
  end

  defp event({:start, [{"config-item", @config} | _], attrs}, acc) do
    name = attrs[{"name", @config}]
    type = attrs[{"type", @config}]

    current =
      if name in acc.allow and type in ["boolean", "int", "long", "short", "double", "float"],
        do: %{name: name, type: type, raw: ""}

    %{acc | current: current, item_count: acc.item_count + 1}
  end

  defp event({:text, [{"config-item", @config} | _], text}, %{current: current} = acc)
       when is_map(current) do
    if byte_size(text) + byte_size(current.raw) <= 1024,
      do: %{acc | current: %{current | raw: current.raw <> text}},
      else: acc
  end

  defp event({:end, [{"config-item", @config} | _]}, %{current: current} = acc)
       when is_map(current) do
    value = ODFMetadata.typed(current.type, current.raw)

    values =
      if is_nil(value),
        do: acc.values,
        else: Map.put(acc.values, current.name, Map.put(current, :value, value))

    %{acc | current: nil, values: values}
  end

  defp event(_, acc), do: acc
end
