defmodule FormatParser.Font.WOFF2Collection do
  @moduledoc """
  WOFF2 collection directory inventory. Bounds the font and reference counts,
  preserves font order and validates shared table indices and outline pairs.
  """
  alias FormatParser.Font.{SFNT, WOFF2Directory}
  @max_fonts 256
  @max_references 8192

  @doc "Identifies common SFNT flavors without accessing any embedded data."
  @spec flavor(binary()) :: :ttf | :otf | :collection | nil
  def flavor(<<0, 1, 0, 0>>), do: :ttf
  def flavor("true"), do: :ttf
  def flavor("OTTO"), do: :otf
  def flavor("ttcf"), do: :collection
  def flavor(_), do: nil

  @doc "Reads collection header and ordered font records following the common directory."
  @spec parse(binary(), list()) :: {map() | nil, binary() | nil, list()}
  def parse(<<version::32, tail::binary>>, tables) do
    case WOFF2Directory.uint255(tail) do
      {:ok, count, rest} when count in 1..@max_fonts ->
        {fonts, rest, warnings} =
          fonts(rest, count, 0, @max_references, List.to_tuple(tables), [], [])

        result(version, count, fonts, rest, warnings, tables)

      _ ->
        {nil, nil, [:invalid_or_limited_woff2_collection_count]}
    end
  end

  def parse(_, _), do: {nil, nil, [:truncated_woff2_collection_header]}

  defp fonts(data, 0, _, _, _, acc, warnings),
    do: {Enum.reverse(acc), data, Enum.reverse(warnings)}

  defp fonts(data, remaining, index, budget, table_tuple, acc, warnings) do
    with {:ok, count, <<raw_flavor::binary-4, rest::binary>>} <- WOFF2Directory.uint255(data),
         true <- count in 1..1024 and count <= budget,
         {:ok, indices, rest} <- indices(rest, count, []) do
      selected = tables(indices, table_tuple)
      format = flavor(raw_flavor)

      value = %{
        index: index,
        flavor: SFNT.tag(raw_flavor),
        flavor_value: :binary.decode_unsigned(raw_flavor),
        sfnt_format: format,
        table_count: count,
        table_indices: indices,
        table_tags: Enum.map(selected, & &1.tag),
        original_table_bytes: Enum.sum(Enum.map(selected, & &1.original_length)),
        stream_table_bytes: Enum.sum(Enum.map(selected, & &1.stream_length))
      }

      issues = font_warnings(value, selected)

      fonts(
        rest,
        remaining - 1,
        index + 1,
        budget - count,
        table_tuple,
        [value | acc],
        Enum.reverse(issues, warnings)
      )
    else
      _ ->
        {Enum.reverse(acc), nil,
         Enum.reverse([{:invalid_or_limited_woff2_collection_font, index} | warnings])}
    end
  end

  defp indices(data, 0, acc), do: {:ok, Enum.reverse(acc), data}

  defp indices(data, remaining, acc) do
    case WOFF2Directory.uint255(data) do
      {:ok, value, rest} -> indices(rest, remaining - 1, [value | acc])
      _ -> :error
    end
  end

  defp tables(indices, tuple) do
    for index <- indices, index < tuple_size(tuple), do: elem(tuple, index)
  end

  defp font_warnings(font, selected) do
    checks = [
      {length(selected) != font.table_count, :invalid_woff2_collection_table_index},
      {Enum.uniq(font.table_indices) != font.table_indices,
       :duplicate_woff2_collection_table_index},
      {font.sfnt_format not in [:ttf, :otf], :unsupported_woff2_collection_flavor}
    ]

    issues = for {true, warning} <- checks, do: warning

    Enum.map(
      issues ++ WOFF2Directory.font_warnings(selected, true, font.sfnt_format),
      &{font.index, &1}
    )
  end

  defp result(version, count, fonts, rest, warnings, tables) do
    usage = fonts |> Enum.flat_map(& &1.table_indices) |> Enum.frequencies()
    shared = for table <- tables, Map.get(usage, table.index, 0) > 1, do: table.index
    unreferenced = for table <- tables, not Map.has_key?(usage, table.index), do: table.index

    checks = [
      {version not in [0x10000, 0x20000], :unsupported_woff2_collection_version},
      {unreferenced != [] and is_binary(rest), :unreferenced_woff2_collection_tables},
      {not consistent_pairs?(fonts, tables), :mismatched_woff2_shared_outline_pair}
    ]

    issues = for {true, warning} <- checks, do: warning

    {%{
       version: version,
       font_count: count,
       fonts: fonts,
       shared_table_indices: shared,
       unreferenced_table_indices: unreferenced,
       reference_count: Enum.sum(Enum.map(fonts, & &1.table_count))
     }, rest, warnings ++ issues}
  end

  defp consistent_pairs?(fonts, tables) do
    table_tuple = List.to_tuple(tables)

    pairs =
      fonts
      |> Enum.flat_map(fn font ->
        selected = tables(font.table_indices, table_tuple)
        glyf = Enum.find(selected, &(&1.tag == "glyf"))
        loca = Enum.find(selected, &(&1.tag == "loca"))
        if glyf && loca, do: [{glyf.index, loca.index}], else: []
      end)
      |> Enum.uniq()

    Enum.uniq_by(pairs, &elem(&1, 0)) == pairs and Enum.uniq_by(pairs, &elem(&1, 1)) == pairs
  end
end
