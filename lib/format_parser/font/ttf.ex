defmodule FormatParser.Font.TTF do
  @moduledoc """
  TrueType/OpenType SFNT metadata without rendering, resolving glyph
  outlines, executing hinting programs or following embedded resources.
  """
  alias FormatParser.Font

  alias FormatParser.Font.{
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
  def parse(file) do
    state = SFNT.open(file)
    {names, nw} = SFNTName.parse(SFNT.table(state, "name"))
    {metrics, mw} = SFNTMetrics.parse(state)
    glyphs = get_in(metrics, ["maxp", :glyph_count])
    {cmap, cw} = SFNTCmap.parse(SFNT.table(state, "cmap"), glyphs)
    {glyph_inventory, gw} = SFNTGlyphInventory.parse(state, metrics)
    {layout, lw} = SFNTLayout.parse(state)
    {variations, vw} = SFNTVariations.parse(state, names[:by_id] || %{})
    {extras, ew} = SFNTExtras.parse(state, names[:by_id] || %{})

    warnings =
      Enum.uniq(state.warnings ++ nw ++ mw ++ cw ++ gw ++ lw ++ vw ++ ew ++ validate(state))

    %Font{
      format: :ttf,
      intrinsics: %{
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
    }
  end

  defp validate(state) do
    for tag <- ["glyf", "loca", "hmtx"],
        is_nil(SFNT.descriptor(state, tag)),
        do: {tag, :missing_truetype_table}
  end
end
