defmodule FormatParser.Font.TTF do
  @moduledoc """
  TrueType/OpenType SFNT metadata without rendering, resolving glyph
  outlines, executing hinting programs or following embedded resources.
  """
  alias FormatParser.Font

  alias FormatParser.Font.{
    CFF,
    SFNT,
    SFNTCmap,
    SFNTExtras,
    SFNTGlyphInventory,
    SFNTLayout,
    SFNTMetrics,
    SFNTName,
    SFNTVariations
  }

  @doc "Reads standalone TrueType metadata from an SFNT file."
  @spec parse(binary()) :: Font.t()
  def parse(file), do: parse_sfnt(file, :ttf)

  @doc "Reads shared SFNT metadata for TrueType or CFF OpenType."
  @spec parse_sfnt(binary(), :ttf | :otf) :: Font.t()
  def parse_sfnt(file, format) do
    state = SFNT.open(file)
    {names, nw} = SFNTName.parse(SFNT.table(state, "name"))
    {metrics, mw} = SFNTMetrics.parse(state)
    glyphs = get_in(metrics, ["maxp", :glyph_count])
    {cmap, cw} = SFNTCmap.parse(SFNT.table(state, "cmap"), glyphs)
    {glyph_inventory, gw} = SFNTGlyphInventory.parse(state, metrics)
    {layout, lw} = SFNTLayout.parse(state)
    {variations, vw} = SFNTVariations.parse(state, names[:by_id] || %{})
    {extras, ew} = SFNTExtras.parse(state, names[:by_id] || %{})

    {outline, ow} = outline(state, format, glyphs)

    warnings =
      Enum.uniq(state.warnings ++ nw ++ mw ++ cw ++ gw ++ lw ++ vw ++ ew ++ ow)

    %Font{
      format: format,
      intrinsics:
        %{
          sfnt: state.header,
          table_count: state.header[:table_count],
          tables: state.tables,
          checksum_valid: state.checksum_valid,
          names: names,
          metrics: metrics,
          glyph_count: glyphs,
          glyph_inventory: glyph_inventory,
          cmap: cmap,
          layout: layout,
          variations: variations,
          extras: extras,
          complete: warnings == [],
          warnings: warnings
        }
        |> Map.merge(outline)
    }
  end

  defp outline(state, :otf, glyphs), do: CFF.parse(state, glyphs)

  defp outline(state, :ttf, _) do
    warnings =
      for tag <- ["glyf", "loca", "hmtx"],
          is_nil(SFNT.descriptor(state, tag)),
          do: {tag, :missing_truetype_table}

    {%{}, warnings}
  end
end
