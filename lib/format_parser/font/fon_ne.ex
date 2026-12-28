defmodule FormatParser.Font.FONNE do
  @moduledoc """
  Bounded Windows New Executable resource directory for resource-only
  font libraries. Does not read code, segments or unrelated resource data.
  """
  import Bitwise
  alias FormatParser.Document.RTFText
  alias FormatParser.Font.SFNT
  @max_resources 1024
  @max_types 256
  @max_shift 16

  @doc "Reads an MZ/NE resource-only Windows font-library candidate."
  @spec parse(binary()) :: {:ok, map(), list(), list()} | :error
  def parse(<<"MZ", _::binary>> = file) do
    with <<offset::little-32>> when offset >= 64 <- SFNT.slice(file, 60, 4),
         bytes when is_binary(bytes) <- SFNT.slice(file, offset, 64),
         {:ok, header} <- header(bytes, offset, byte_size(file)),
         directory when is_binary(directory) <-
           SFNT.slice(file, header.resource_table_offset, header.resource_table_length),
         <<shift::little-16, records::binary>> when shift <= @max_shift <- directory,
         {:ok, raw, names_start} <- types(records, 2, @max_types, @max_resources, []) do
      header = Map.put(header, :resource_alignment_shift, shift)
      resources = Enum.map(raw, &resource(&1, directory, names_start, header, byte_size(file)))
      {resources, warnings} = validate_ranges(resources, byte_size(file))
      {:ok, Map.put(header, :resource_count, length(resources)), resources, warnings}
    else
      _ -> :error
    end
  end

  def parse(_), do: :error

  defp header(
         <<"NE", linker_major, linker_minor, entry_offset::little-16, entry_length::little-16,
           _crc::little-32, flags::little-16, auto_data::little-16, _heap::little-16,
           _stack::little-16, initial_csip::little-32, initial_sssp::little-32,
           segments::little-16, modules::little-16, nonresident_length::little-16,
           segment_offset::little-16, resource_offset::little-16, resident_offset::little-16,
           module_offset::little-16, import_offset::little-16, nonresident_offset::little-32,
           moveable_entries::little-16, sector_shift::little-16, resource_count::little-16,
           target_os, other_flags, _::binary-6, windows_version::little-16>>,
         offset,
         file_size
       )
       when segments == 0 and initial_csip == 0 and initial_sssp == 0 and auto_data == 0 and
              target_os in [2, 4] and resource_offset >= 64 and resident_offset > resource_offset do
    header = %{
      ne_offset: offset,
      linker_version: {linker_major, linker_minor},
      flags: flags,
      library: band(flags, 0x8000) != 0,
      target_os: target_os,
      other_flags: other_flags,
      expected_windows_version: {bsr(windows_version, 8), band(windows_version, 255)},
      segment_count: segments,
      module_reference_count: modules,
      movable_entry_count: moveable_entries,
      sector_alignment_shift: sector_shift,
      declared_resource_count: resource_count,
      resource_table_offset: offset + resource_offset,
      resource_table_length: resident_offset - resource_offset,
      resident_name_table_offset: offset + resident_offset,
      nonresident_name_table_offset: nonresident_offset,
      nonresident_name_table_length: nonresident_length
    }

    end_of_headers =
      max(
        offset +
          Enum.max([
            segment_offset,
            resident_offset,
            module_offset,
            import_offset,
            entry_offset + entry_length
          ]),
        nonresident_offset + nonresident_length
      )

    header_extent(header, end_of_headers, file_size, segment_offset <= resource_offset)
  end

  defp header(_, _, _), do: :error

  defp header_extent(header, ending, size, true) when ending <= size,
    do: {:ok, Map.put(header, :minimum_data_offset, ending)}

  defp header_extent(_, _, _, _), do: :error

  defp types(<<0::little-16, _::binary>>, position, _, _, acc),
    do: {:ok, Enum.reverse(acc), position + 2}

  defp types(
         <<id::little-16, count::little-16, _reserved::little-32, rest::binary>>,
         position,
         types_left,
         budget,
         acc
       )
       when id > 0 and count > 0 and types_left > 0 and count <= budget and
              byte_size(rest) >= count * 12 do
    bytes = count * 12
    <<entries::binary-size(bytes), tail::binary>> = rest

    raw =
      for <<offset::little-16, size::little-16, flags::little-16, name::little-16,
            _reserved::little-32 <- entries>>,
          do: {id, offset, size, flags, name}

    types(tail, position + 8 + bytes, types_left - 1, budget - count, Enum.reverse(raw, acc))
  end

  defp types(_, _, _, _, _), do: :error

  defp resource({type, offset, size, flags, name}, directory, names_start, h, file_size) do
    start = bsl(offset, h.resource_alignment_shift)
    length = bsl(size, h.resource_alignment_shift)
    type_id = id(type)
    name_id = id(name)

    kind = kind(type_id)

    label = if kind != :other and is_nil(name_id), do: name(directory, name, names_start)

    %{
      type_id: type_id,
      kind: kind,
      id: name_id,
      name: label,
      name_id_valid: is_integer(name_id) or is_binary(label) or kind == :other,
      offset: start,
      length: length,
      flags: flags,
      movable: band(flags, 0x10) != 0,
      shared: band(flags, 0x20) != 0,
      preload: band(flags, 0x40) != 0,
      valid: start >= h.minimum_data_offset and length > 0 and start + length <= file_size,
      overlap: false
    }
  end

  defp kind(7), do: :font_directory
  defp kind(8), do: :font
  defp kind(_), do: :other

  defp id(value) when band(value, 0x8000) != 0, do: band(value, 0x7FFF)
  defp id(_), do: nil

  defp name(data, offset, minimum) when offset >= minimum do
    case SFNT.slice(data, offset, 1) do
      <<n>> when n > 0 ->
        case SFNT.slice(data, offset + 1, n) do
          bytes when is_binary(bytes) -> RTFText.decode_bytes(bytes, 1252)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp name(_, _, _), do: nil

  defp validate_ranges(resources, file_size) do
    indexed = Enum.with_index(resources)

    sorted =
      indexed
      |> Enum.filter(fn {r, _} -> r.length > 0 and r.offset < file_size end)
      |> Enum.sort_by(fn {r, _} -> r.offset end)

    {_, overlaps} = Enum.reduce(sorted, {nil, MapSet.new()}, &overlap/2)

    resources =
      Enum.map(indexed, fn {r, index} ->
        if MapSet.member?(overlaps, index), do: %{r | overlap: true, valid: false}, else: r
      end)

    warnings =
      for %{valid: false} = r <- resources,
          r.kind != :other,
          do:
            {r.kind, r.id,
             if(r.overlap, do: :overlapping_fon_resource, else: :invalid_fon_resource_range)}

    {resources, warnings ++ identity_warnings(resources)}
  end

  defp identity_warnings(resources) do
    names =
      for r <- resources,
          r.kind != :other and not r.name_id_valid,
          do: {r.kind, :invalid_fon_resource_name}

    identifiers =
      for r <- resources, r.kind != :other and r.name_id_valid, do: {r.kind, r.id || r.name}

    duplicates =
      if Enum.uniq(identifiers) == identifiers, do: [], else: [:duplicate_fon_resource_identifier]

    names ++ duplicates
  end

  defp overlap(current, {nil, marked}), do: {current, marked}

  defp overlap({r, i} = current, {{prev, j} = previous, marked}) do
    finish = prev.offset + prev.length
    marked = if r.offset < finish, do: marked |> MapSet.put(i) |> MapSet.put(j), else: marked
    next = if r.offset + r.length > finish, do: current, else: previous
    {next, marked}
  end
end
