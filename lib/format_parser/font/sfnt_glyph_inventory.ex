defmodule FormatParser.Font.SFNTGlyphInventory do
  @moduledoc """
  Structural loca and horizontal/vertical metric-array inventory. Reads
  declared glyph offsets and metric numbers, never the glyph outlines.
  """
  alias FormatParser.Font.SFNT

  @doc "Validates glyph offsets and aggregates declared metrics without per-glyph output."
  @spec parse(map(), map()) :: {map(), list()}
  def parse(state, metrics) do
    glyphs = get_in(metrics, ["maxp", :glyph_count])
    format = get_in(metrics, ["head", :index_to_loca_format])

    {loca, lw} =
      if state.header[:signature] == "OTTO" and is_nil(SFNT.descriptor(state, "loca")),
        do: {nil, nil},
        else: loca(state, glyphs, format)

    {horizontal, hw} = metric(state, metrics, glyphs, "hhea", "hmtx", true)
    {vertical, vw} = metric(state, metrics, glyphs, "vhea", "vmtx", false)

    {%{loca: loca, horizontal_metrics: horizontal, vertical_metrics: vertical},
     Enum.reject([lw, hw, vw], &is_nil/1)}
  end

  defp loca(state, glyphs, format) when is_integer(glyphs) and format in [0, 1] do
    bytes = if format == 0, do: 2, else: 4
    glyph_table = SFNT.descriptor(state, "glyf")

    with data when is_binary(data) <- SFNT.table(state, "loca"),
         true <- byte_size(data) >= (glyphs + 1) * bytes,
         %{length: size} <- glyph_table do
      data
      |> binary_part(0, (glyphs + 1) * bytes)
      |> offsets(format)
      |> loca_summary(format, size)
    else
      _ -> {nil, :invalid_or_missing_sfnt_loca}
    end
  end

  defp loca(_, _, _), do: {nil, nil}

  defp offsets(data, 0), do: for(<<n::16 <- data>>, do: n * 2)
  defp offsets(data, 1), do: for(<<n::32 <- data>>, do: n)

  defp loca_summary(offsets, format, size) do
    lengths = Enum.zip_with(offsets, Enum.drop(offsets, 1), &(&2 - &1))

    valid =
      Enum.all?(lengths, &(&1 >= 0)) and List.first(offsets) == 0 and
        List.last(offsets) <= size and Enum.all?(offsets, &(rem(&1, 2) == 0))

    if valid do
      {%{
         format: format,
         entry_count: length(offsets),
         empty_glyph_count: Enum.count(lengths, &(&1 == 0)),
         encoded_glyph_bytes: List.last(offsets),
         maximum_glyph_record_bytes: Enum.max(lengths, fn -> 0 end)
       }, nil}
    else
      {nil, :invalid_sfnt_loca_offsets}
    end
  end

  defp metric(state, metrics, glyphs, header, tag, required) do
    case {get_in(metrics, [header, :long_metric_count]), SFNT.table(state, tag)} do
      {count, data}
      when is_integer(glyphs) and is_integer(count) and count > 0 and count <= glyphs and
             is_binary(data) ->
        metric_values(data, count, glyphs, tag)

      _ ->
        {nil, if(required or SFNT.descriptor(state, tag), do: {tag, :invalid_sfnt_metric_array})}
    end
  end

  defp metric_values(data, count, glyphs, tag) do
    bytes = count * 4
    bearings = (glyphs - count) * 2

    case data do
      <<long::binary-size(bytes), short::binary-size(bearings), _::binary>> ->
        values = for <<advance::16, side::signed-16 <- long>>, do: {advance, side}
        advances = Enum.map(values, &elem(&1, 0))
        sides = Enum.map(values, &elem(&1, 1)) ++ for(<<side::signed-16 <- short>>, do: side)

        {%{
           long_metric_count: count,
           glyph_metric_count: glyphs,
           minimum_advance: Enum.min(advances),
           maximum_advance: Enum.max(advances),
           minimum_side_bearing: Enum.min(sides),
           maximum_side_bearing: Enum.max(sides)
         }, nil}

      _ ->
        {nil, {tag, :truncated_sfnt_metric_array}}
    end
  end
end
