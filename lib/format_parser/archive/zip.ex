defmodule FormatParser.Archive.ZIP do
  @moduledoc """
  Bounded ZIP archive metadata inventory. Reads central and local headers,
  ZIP64 and data descriptors but never extracts, inflates or decrypts file
  contents. Kept separate from the strict OPC package part reader because
  arbitrary archive names, duplicate entries and split disks are descriptors.
  """
  alias FormatParser.Archive
  alias FormatParser.Archive.{ZIPEnd, ZIPEntry, ZIPFields}
  @max_entries 8192
  @max_directory 8 * 1024 * 1024
  @local_budget 8 * 1024 * 1024
  @extra_fields_budget 16_384

  @doc "Reads ZIP archive metadata without accessing any embedded file."
  @spec parse(binary()) :: Archive.t()
  def parse(file) do
    case ZIPEnd.parse(file) do
      {:ok, header, warnings} -> central_archive(file, header, warnings)
      :error -> local_archive(file)
    end
  end

  @doc "Recognizes a final archive directory for non-local ZIP start signatures."
  @spec recognizable?(binary()) :: boolean()
  def recognizable?(file) do
    case ZIPEnd.parse(file) do
      {:ok, _, []} -> true
      _ -> false
    end
  end

  @doc "Recognizes a final split disk when its complete directory starts on that disk."
  @spec split_recognizable?(binary()) :: boolean()
  def split_recognizable?(file) do
    case ZIPEnd.parse(file) do
      {:ok, %{split: true, disk: disk, directory_disk: disk, directory_offset: offset}, []} ->
        ZIPFields.slice(file, offset, 4) in [<<"PK", 1, 2>>, <<"PK", 6, 8>>]

      _ ->
        false
    end
  end

  defp central_archive(file, header, warnings) do
    {entries, extra_records, directory_warnings} = directory(file, header)
    {entries, local_warnings} = verify_local(file, entries, header)
    {entries, overlap_warnings} = check_overlaps(entries)
    entries = Enum.map(entries, &Map.delete(&1, :raw_name))

    split_warnings = if header.split, do: [:zip_split_archive], else: []

    warnings =
      warnings ++ directory_warnings ++ local_warnings ++ overlap_warnings ++ split_warnings

    result(:central_directory, header, entries, extra_records, warnings, marker(file))
  end

  defp directory(_, %{disk: disk, directory_disk: directory_disk})
       when is_integer(disk) and is_integer(directory_disk) and directory_disk < disk,
       do: {[], %{}, [:zip_directory_on_another_disk]}

  defp directory(file, %{
         directory_offset: offset,
         directory_size: size,
         entry_count: count,
         directory_end_limit: finish
       })
       when is_integer(offset) and is_integer(size) and is_integer(count) and
              offset + size == finish do
    length = min(size, @max_directory)
    number = min(count, @max_entries)

    warnings =
      if(length < size, do: [:zip_directory_size_limit], else: []) ++
        if number < count, do: [:zip_entry_limit], else: []

    case ZIPFields.slice(file, offset, length) do
      bytes when is_binary(bytes) ->
        {extra, bytes, extra_warnings} = archive_extra(bytes)
        {entries, rest, issues} = central_entries(bytes, number, 0, @extra_fields_budget, [], [])
        {signature, trailing} = digital_signature(rest, warnings)

        {entries, %{archive_extra_data: extra, digital_signature: signature},
         warnings ++ extra_warnings ++ issues ++ trailing}

      _ ->
        {[], %{}, [:invalid_zip_directory_extent]}
    end
  end

  defp directory(_, _), do: {[], %{}, [:unavailable_zip_directory]}

  defp archive_extra(<<"PK", 6, 8, size::little-32, rest::binary>>) when byte_size(rest) >= size,
    do: {%{length: size}, binary_part(rest, size, byte_size(rest) - size), []}

  defp archive_extra(<<"PK", 6, 8, _::binary>>),
    do: {nil, <<>>, [:truncated_zip_archive_extra_data]}

  defp archive_extra(bytes), do: {nil, bytes, []}

  defp central_entries(data, 0, _, _, acc, warnings),
    do: {Enum.reverse(acc), data, Enum.reverse(warnings)}

  defp central_entries(data, count, index, budget, acc, warnings) do
    case ZIPEntry.central(data, index, budget) do
      {:ok, entry, rest, issues} ->
        entry = Map.put(entry, :warnings, issues)

        central_entries(
          rest,
          count - 1,
          index + 1,
          budget - length(entry.extra.fields),
          [entry | acc],
          entry_warnings(index, issues, warnings)
        )

      :error ->
        {Enum.reverse(acc), data, Enum.reverse([{:invalid_zip_central_entry, index} | warnings])}
    end
  end

  defp digital_signature(_, [_ | _]), do: {nil, []}
  defp digital_signature(<<>>, []), do: {nil, []}

  defp digital_signature(<<"PK", 5, 5, size::little-16, rest::binary>>, [])
       when byte_size(rest) == size,
       do: {%{length: size, verified: false}, []}

  defp digital_signature(_, []), do: {nil, [:unexpected_zip_directory_trailing_data]}

  defp verify_local(file, entries, header) do
    {entries, {warnings, _}} =
      Enum.map_reduce(entries, {[], local_budget()}, fn entry, {acc, budget} ->
        {value, issues, remaining} = ZIPEntry.verify(file, entry, header, budget)

        {Map.update!(value, :warnings, &Enum.uniq(&1 ++ issues)),
         {entry_warnings(entry.index, issues, acc), remaining}}
      end)

    {entries, Enum.reverse(warnings)}
  end

  defp entry_warnings(index, issues, warnings),
    do:
      Enum.reduce(issues, warnings, fn issue, acc ->
        if length(acc) < 256, do: [{index, issue} | acc], else: acc
      end)

  defp check_overlaps(entries) do
    ranges =
      for %{index: index, local_header: %{offset: start, extent_end: finish}} <- entries,
          do: {start, finish, index}

    {_, marked} = ranges |> Enum.sort() |> Enum.reduce({nil, MapSet.new()}, &overlap/2)

    entries =
      Enum.map(entries, fn entry ->
        if MapSet.member?(marked, entry.index) do
          entry
          |> Map.put(:local_header, %{available: false, reason: :overlapping_zip_local_extent})
          |> Map.update!(:warnings, &[:overlapping_zip_local_extent | &1])
        else
          entry
        end
      end)

    warnings = if MapSet.size(marked) == 0, do: [], else: [:overlapping_zip_local_extents]
    {entries, warnings}
  end

  defp overlap(current, {nil, marked}), do: {current, marked}

  defp overlap(
         {start, finish, index} = current,
         {{_, previous_finish, previous_index} = previous, marked}
       ) do
    marked =
      if start < previous_finish,
        do: marked |> MapSet.put(index) |> MapSet.put(previous_index),
        else: marked

    next = if finish > previous_finish, do: current, else: previous
    {next, marked}
  end

  defp local_budget, do: %{bytes: @local_budget, fields: @extra_fields_budget}

  defp local_archive(file) do
    offset = if marker(file), do: 4, else: 0
    {entries, warnings} = local_entries(file, offset, 0, local_budget(), [], [])

    result(
      :local_headers,
      nil,
      entries,
      %{},
      [:missing_or_invalid_zip_eocd | warnings],
      marker(file)
    )
  end

  defp local_entries(_, _, @max_entries, _, acc, warnings),
    do: {Enum.reverse(acc), Enum.reverse([:zip_entry_limit | warnings])}

  defp local_entries(file, offset, index, budget, acc, warnings) do
    case ZIPEntry.local(file, offset, byte_size(file), budget) do
      {:ok, local, issues} ->
        local = Map.delete(local, :raw_name)
        kind = if String.ends_with?(local.name, "/"), do: :directory, else: :file

        value =
          Map.merge(local, %{
            index: index,
            kind: kind,
            comment: nil,
            compression_ratio: ZIPFields.ratio(local.compressed_size, local.size),
            warnings: issues
          })

        value =
          if local.flags.data_descriptor,
            do: Map.merge(value, %{size: nil, compressed_size: nil, compression_ratio: nil}),
            else: value

        continue_local(
          file,
          local,
          value,
          index,
          budget,
          acc,
          entry_warnings(index, issues, warnings)
        )

      :error ->
        {Enum.reverse(acc), Enum.reverse([:invalid_or_limited_zip_local_header | warnings])}
    end
  end

  defp continue_local(file, local, value, index, budget, acc, warnings) do
    {finish, issue} = next_local(file, local)

    if is_integer(finish) and finish < byte_size(file) and issue == nil do
      local_entries(
        file,
        finish,
        index + 1,
        ZIPEntry.spend_local(budget, local),
        [value | acc],
        warnings
      )
    else
      warnings = if issue, do: [{index, issue} | warnings], else: warnings
      {Enum.reverse([value | acc]), Enum.reverse(warnings)}
    end
  end

  defp next_local(_, %{flags: %{data_descriptor: true}}),
    do: {nil, :zip_streamed_entry_without_central_sizes}

  defp next_local(file, %{compressed_size: size, data_offset: offset})
       when is_integer(size) and offset + size <= byte_size(file),
       do: {offset + size, nil}

  defp next_local(_, _), do: {nil, :truncated_zip_local_payload}

  defp marker(<<"PK", 7, 8, "PK", 3, 4, _::binary>>), do: :spanned
  defp marker(<<"PK", 0x30, 0x30, "PK", 3, 4, _::binary>>), do: :temporary_spanned
  defp marker(_), do: nil

  defp result(source, header, entries, extra, warnings, marker) do
    totals = totals(entries)
    duplicate = duplicate_count(entries)
    warnings = if duplicate > 0, do: [:duplicate_zip_entry_name | warnings], else: warnings

    warnings =
      if totals.unsafe_path_count > 0, do: [:unsafe_zip_entry_paths | warnings], else: warnings

    count = if(header, do: header.entry_count)
    complete = source == :central_directory and warnings == [] and count == length(entries)

    %Archive{
      format: :zip,
      intrinsics: %{
        source: source,
        eocd: header,
        zip64: (header != nil and header.zip64 != nil) or Enum.any?(entries, &zip64_entry?/1),
        split_marker: marker,
        entries: entries,
        entry_count: length(entries),
        declared_entry_count: count,
        totals: Map.put(totals, :duplicate_name_count, duplicate),
        directory_records: extra,
        payloads_read: false,
        complete: complete,
        warnings: Enum.uniq(warnings)
      }
    }
  end

  defp zip64_entry?(%{zip64: true}), do: true
  defp zip64_entry?(%{local_header: %{zip64: true}}), do: true
  defp zip64_entry?(_), do: false

  defp duplicate_count(entries) do
    names = Enum.map(entries, & &1.name)
    length(names) - length(Enum.uniq(names))
  end

  defp totals(entries) do
    sizes = Enum.filter(entries, &(is_integer(&1.size) and is_integer(&1.compressed_size)))
    size = Enum.sum(Enum.map(sizes, & &1.size))
    compressed = Enum.sum(Enum.map(sizes, & &1.compressed_size))
    kinds = Enum.frequencies_by(entries, & &1.kind)

    %{
      uncompressed_bytes: size,
      compressed_bytes: compressed,
      sizes_known_count: length(sizes),
      compression_ratio: ZIPFields.ratio(compressed, size),
      file_count: Map.get(kinds, :file, 0),
      directory_count: Map.get(kinds, :directory, 0),
      symlink_count: Map.get(kinds, :symlink, 0),
      special_count: Map.get(kinds, :special, 0),
      encrypted_count: Enum.count(entries, & &1.flags.encrypted),
      unsafe_path_count: Enum.count(entries, &(&1.path_issues != [])),
      method_counts: Enum.frequencies_by(entries, & &1.method_id)
    }
  end
end
