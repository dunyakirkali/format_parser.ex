defmodule FormatParser.Archive.ISOPathTable do
  @moduledoc "Bounded ISO type-L/type-M path table inventories and mirror comparison."
  alias FormatParser.Archive.{ISOFields, ZIPFields}
  @max_table 1024 * 1024
  @max_records 4096

  @doc "Reads declared mandatory and optional path-table copies without following their extents."
  @spec parse(binary(), map(), non_neg_integer()) :: {map(), non_neg_integer()}
  def parse(file, volume, budget) do
    volume = Map.put(volume, :image_size, byte_size(file))
    size = volume.path_table_size
    locations = volume.path_table_locations
    fields = [little: :little, big: :big, optional_little: :little, optional_big: :big]

    {tables, remaining} =
      Enum.map_reduce(fields, budget, fn {key, endian}, left ->
        lba = Map.fetch!(locations, key)
        {result, left} = table(file, volume, lba, size, endian, left, key in [:little, :big])
        {{key, result}, left}
      end)

    tables = Map.new(tables)
    consistency = consistent(tables)

    warnings =
      Enum.flat_map(Map.values(tables), fn table -> if table, do: table.warnings, else: [] end)

    warnings = if consistency == false, do: [:iso_path_table_mismatch | warnings], else: warnings
    {%{copies: tables, consistent: consistency, warnings: Enum.uniq(warnings)}, remaining}
  end

  defp table(_, _, 0, _, _, left, false), do: {nil, left}

  defp table(_, _, 0, _, _, left, true),
    do: {%{valid: false, warnings: [:missing_iso_path_table]}, left}

  defp table(_, _, lba, size, endian, left, _) when size > @max_table or size > left,
    do:
      {%{lba: lba, size: size, endian: endian, valid: false, warnings: [:iso_path_table_budget]},
       left}

  defp table(file, volume, lba, size, endian, left, _) do
    offset = lba * volume.logical_block_size
    base = %{lba: lba, offset: offset, size: size, endian: endian}

    with true <- size > 0 and offset + size <= volume.volume_bytes,
         bytes when is_binary(bytes) <- ZIPFields.slice(file, offset, size),
         {:ok, records} <- records(bytes, volume, endian, 1, []) do
      issues = table_issues(records, volume)
      {Map.merge(base, %{valid: issues == [], records: records, warnings: issues}), left - size}
    else
      _ ->
        {Map.merge(base, %{valid: false, warnings: [:invalid_iso_path_table]}),
         max(0, left - size)}
    end
  end

  defp records(<<>>, _, _, number, acc) when number > 1, do: {:ok, Enum.reverse(acc)}
  defp records(_, _, _, number, _) when number > @max_records, do: :error

  defp records(
         <<name_len, xa, numeric::binary-size(6), rest::binary>>,
         volume,
         endian,
         number,
         acc
       )
       when name_len > 0 do
    pad = rem(name_len, 2)

    with true <- byte_size(rest) >= name_len + pad,
         <<id::binary-size(name_len), padding::binary-size(pad), tail::binary>> <- rest,
         true <- padding in [<<>>, <<0>>],
         {lba, parent} <- numeric(numeric, endian),
         true <- valid_parent?(id, parent, number),
         {:ok, name} <- ISOFields.identifier(id, volume.encoding, true) do
      offset = (lba + xa) * volume.logical_block_size

      record = %{
        number: number,
        parent_number: parent,
        name: name.name,
        extent_lba: lba,
        extended_attribute_blocks: xa,
        extent_offset: offset,
        extent_in_volume: offset < volume.volume_bytes,
        extent_in_image: offset < volume.image_size
      }

      records(tail, volume, endian, number + 1, [record | acc])
    else
      _ -> :error
    end
  end

  defp records(_, _, _, _, _), do: :error

  defp numeric(<<lba::little-32, parent::little-16>>, :little), do: {lba, parent}
  defp numeric(<<lba::big-32, parent::big-16>>, :big), do: {lba, parent}
  defp valid_parent?(<<0>>, 1, 1), do: true
  defp valid_parent?(<<0>>, _, _), do: false
  defp valid_parent?(<<1>>, _, _), do: false
  defp valid_parent?(_, parent, number), do: number > 1 and parent > 0 and parent < number

  defp table_issues(records, volume) do
    if(hd(records).extent_lba == volume.root.extent_lba,
      do: [],
      else: [:iso_path_table_root_mismatch]
    ) ++
      if(Enum.all?(records, &(&1.extent_in_volume and &1.extent_in_image)),
        do: [],
        else: [:iso_path_table_extent_out_of_bounds]
      )
  end

  defp consistent(%{little: %{valid: true, records: l}, big: %{valid: true, records: m}} = tables) do
    l == m and optional_matches?(tables.optional_little, l) and
      optional_matches?(tables.optional_big, m)
  end

  defp consistent(_), do: nil
  defp optional_matches?(nil, _), do: true
  defp optional_matches?(%{valid: true, records: records}, expected), do: records == expected
  defp optional_matches?(_, _), do: false
end
