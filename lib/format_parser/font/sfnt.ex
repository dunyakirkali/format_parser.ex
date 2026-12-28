defmodule FormatParser.Font.SFNT do
  @moduledoc """
  Bounded OpenType/SFNT table directory reader. Shared by font metadata
  readers; validates offsets, sizes, duplicate tags and overlaps, and
  verifies checksums within a fixed budget without interpreting glyph data.
  """
  import Bitwise
  @max_tables 1024
  @max_table 8 * 1024 * 1024
  @checksum_budget 16 * 1024 * 1024

  @doc "Reads a standalone SFNT header and table directory."
  @spec open(binary()) :: map()
  def open(
        <<signature::binary-4, count::16, search::16, selector::16, shift::16, rest::binary>> =
          file
      ) do
    header = %{
      signature: signature,
      table_count: count,
      search_range: search,
      entry_selector: selector,
      range_shift: shift
    }

    if count in 1..@max_tables and count * 16 <= byte_size(rest) do
      directory(file, header, binary_part(rest, 0, count * 16))
    else
      warning =
        if count > @max_tables, do: :sfnt_table_limit, else: :invalid_or_truncated_sfnt_directory

      %{
        file: file,
        header: header,
        tables: [],
        entries: %{},
        warnings: [warning],
        checksum_valid: nil
      }
    end
  end

  def open(file),
    do: %{
      file: file,
      header: %{},
      tables: [],
      entries: %{},
      warnings: [:truncated_sfnt_header],
      checksum_valid: nil
    }

  defp directory(file, header, data) do
    limit = 12 + header.table_count * 16

    entries =
      for <<tag::binary-4, checksum::32, offset::32, size::32 <- data>>,
        do: descriptor(file, limit, tag, checksum, offset, size)

    duplicates =
      entries |> Enum.frequencies_by(& &1.tag) |> Enum.filter(fn {_, n} -> n > 1 end) |> Map.new()

    overlapping = overlap_tags(entries)
    entries = Enum.map(entries, &validate_entry(&1, duplicates, overlapping))
    {tables, _} = Enum.map_reduce(entries, @checksum_budget, &verify(file, &1, &2))
    warnings = entries_warnings(tables) ++ header_warnings(header)
    indexes = Map.new(Enum.filter(tables, & &1.valid), &{&1.tag, &1})

    whole_checksum =
      if byte_size(file) <= @checksum_budget and Map.has_key?(indexes, "head"),
        do: sum(file) == 0xB1B0AFBA,
        else: nil

    warnings =
      if whole_checksum == false, do: [:sfnt_file_checksum_mismatch | warnings], else: warnings

    %{
      file: file,
      header: header,
      tables: tables,
      entries: indexes,
      warnings: warnings,
      checksum_valid: whole_checksum
    }
  end

  defp descriptor(file, limit, tag, checksum, offset, size) do
    valid = offset >= limit and offset + size <= byte_size(file) and printable_tag?(tag)

    %{
      tag: tag(tag),
      display_tag: tag(tag),
      checksum: checksum,
      offset: offset,
      length: size,
      aligned: rem(offset, 4) == 0,
      valid: valid,
      duplicate: false,
      overlap: false,
      checksum_valid: nil
    }
  end

  defp overlap_tags(entries) do
    entries
    |> Enum.filter(&(&1.valid and &1.length > 0))
    |> Enum.sort_by(& &1.offset)
    |> Enum.reduce({nil, %{}}, &overlap/2)
    |> elem(1)
  end

  defp overlap(item, {nil, acc}), do: {item, acc}

  defp overlap(item, {previous, acc}) do
    finish = previous.offset + previous.length

    if item.offset < finish do
      next = if item.offset + item.length > finish, do: item, else: previous
      {next, acc |> Map.put(item.tag, true) |> Map.put(previous.tag, true)}
    else
      {item, acc}
    end
  end

  defp validate_entry(item, duplicates, overlapping) do
    duplicate = Map.has_key?(duplicates, item.tag)
    overlaps = Map.has_key?(overlapping, item.tag)

    %{
      item
      | duplicate: duplicate,
        overlap: overlaps,
        valid: item.valid and not duplicate and not overlaps
    }
  end

  defp verify(file, %{valid: true, length: n} = item, budget)
       when n <= budget and n <= @max_table do
    data = binary_part(file, item.offset, n)
    result = checksum(data, item.tag) == item.checksum
    {%{item | checksum_valid: result}, budget - n}
  end

  defp verify(_, item, budget), do: {item, budget}

  defp checksum(<<first::binary-8, _::32, rest::binary>>, "head"),
    do: band(sum(first) + sum(rest), 0xFFFFFFFF)

  defp checksum(data, _), do: sum(data)

  defp sum(data), do: sum(data, 0)
  defp sum(<<word::32, rest::binary>>, acc), do: sum(rest, band(acc + word, 0xFFFFFFFF))
  defp sum(<<>>, acc), do: acc

  defp sum(data, acc) do
    pad = (4 - byte_size(data)) * 8
    <<word::32>> = <<data::binary, 0::size(pad)>>
    band(acc + word, 0xFFFFFFFF)
  end

  defp entries_warnings(tables) do
    Enum.flat_map(tables, fn item ->
      checks = [
        {not item.valid, :invalid_sfnt_table},
        {item.duplicate, :duplicate_sfnt_tag},
        {item.overlap, :overlapping_sfnt_table},
        {not item.aligned, :unaligned_sfnt_table},
        {item.checksum_valid == false, :sfnt_table_checksum_mismatch},
        {item.valid and is_nil(item.checksum_valid), :sfnt_checksum_not_checked}
      ]

      for {true, warning} <- checks, do: {item.display_tag, warning}
    end)
  end

  defp header_warnings(header) do
    {power, exponent} = powers(header.table_count, 1, 0)

    if header.search_range == power * 16 and header.entry_selector == exponent and
         header.range_shift == header.table_count * 16 - power * 16,
       do: [],
       else: [:invalid_sfnt_search_parameters]
  end

  defp powers(n, p, e) when p * 2 <= n, do: powers(n, p * 2, e + 1)
  defp powers(_, p, e), do: {p, e}

  defp printable_tag?(tag),
    do: byte_size(tag) == 4 and Enum.all?(:binary.bin_to_list(tag), &(&1 in 32..126))

  @doc "Returns a printable four-byte tag or its hex descriptor for invalid bytes."
  @spec tag(binary()) :: binary()
  def tag(tag), do: if(printable_tag?(tag), do: tag, else: Base.encode16(tag))

  @doc "Reads an individually validated table up to the selected-table byte limit."
  @spec table(map(), binary()) :: binary() | nil
  def table(state, tag) do
    case state.entries[tag] do
      %{length: n, offset: offset} when n <= @max_table -> binary_part(state.file, offset, n)
      _ -> nil
    end
  end

  @doc "Returns a validated table descriptor without reading its contents."
  @spec descriptor(map(), binary()) :: map() | nil
  def descriptor(state, tag), do: Map.get(state.entries, tag)

  @doc "Reads a bounded exact subrange relative to a table."
  @spec slice(binary(), integer(), integer()) :: binary() | nil
  def slice(data, offset, size)
      when is_binary(data) and is_integer(offset) and is_integer(size) and offset >= 0 and
             size >= 0 and offset + size <= byte_size(data),
      do: binary_part(data, offset, size)

  def slice(_, _, _), do: nil

  @doc "Converts a signed 16.16 Fixed integer."
  @spec fixed(integer()) :: float()
  def fixed(n), do: n / 65_536

  @doc "Converts a signed F2DOT14 integer."
  @spec f2dot14(integer()) :: float()
  def f2dot14(n), do: n / 16_384
end
