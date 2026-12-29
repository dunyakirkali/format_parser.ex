defmodule FormatParser.Archive.ISODirectory do
  @moduledoc """
  Bounded ISO directory hierarchy traversal. Only validated directory extents
  and SUSP continuation metadata are read, never ordinary file content.
  """
  alias FormatParser.Archive.{ISOFields, ISORecord, IsoRockRidge, ZIPFields}
  @max_records 4096
  @max_dirs 1024
  @max_dir_bytes 4 * 1024 * 1024
  @max_dir 2 * 1024 * 1024
  @max_depth 32
  @max_path 4096
  @max_ce 2 * 1024 * 1024
  @sector 2048

  @doc "Reads one primary or Joliet hierarchy from its validated volume descriptor."
  @spec parse(binary(), map()) :: map()
  def parse(bytes, volume) do
    file = binary_part(bytes, 0, min(byte_size(bytes), volume.volume_bytes))

    state = %{
      records_left: @max_records,
      dirs_left: @max_dirs,
      bytes_left: @max_dir_bytes,
      ce_left: @max_ce,
      seen: MapSet.new(),
      entries: [],
      warnings: [],
      complete: true,
      susp: nil
    }

    {root, state} = root(file, volume, state)
    state = walk(file, volume, [{volume.root, "", 0}], state)
    entries = Enum.reverse(state.entries)

    %{
      encoding: volume.encoding,
      volume_descriptor_offset: volume.offset,
      root: root,
      susp: state.susp,
      entries: entries,
      statistics: stats(entries, state),
      complete: state.complete,
      warnings: Enum.reverse(state.warnings)
    }
  end

  defp root(file, volume, state) do
    root = volume.root
    extent = ISOFields.extent(root, volume, byte_size(file))
    base = Map.merge(root, %{extent: extent})

    if volume.encoding == :iso9660 and extent.in_bounds and root.data_length > 0 do
      root_susp(file, volume, state, base)
    else
      {base, state}
    end
  end

  defp root_susp(file, volume, state, root) do
    with {:ok, dot} <- dot(file, root.extent.data_offset, volume),
         true <- dot.extent_lba == root.extent_lba and dot.data_length == root.data_length,
         {:ok, susp} <- IsoRockRidge.discover_skip(dot.system_use) do
      info =
        IsoRockRidge.parse(
          file,
          dot.system_use,
          volume.logical_block_size,
          susp.root_skip_bytes,
          state.ce_left
        )

      state = add_rr(%{state | susp: susp}, info)
      {Map.put(root, :rock_ridge, info), state}
    else
      _ -> {root, state}
    end
  end

  defp walk(_, _, [], state), do: state
  defp walk(_, _, _, %{records_left: 0} = state), do: warn(state, :iso_directory_record_limit)
  defp walk(_, _, _, %{dirs_left: 0} = state), do: warn(state, :iso_directory_limit)

  defp walk(file, volume, [{record, path, depth} | queue], state) do
    extent = ISOFields.extent(record, volume, byte_size(file))
    key = extent.data_offset

    result =
      with :ok <- directory_allowed(record, extent, depth, state, key),
           do: validate_directory(file, volume, record, extent)

    case result do
      :ok ->
        state = %{
          state
          | seen: MapSet.put(state.seen, key),
            dirs_left: state.dirs_left - 1,
            bytes_left: state.bytes_left - record.data_length
        }

        bytes = ZIPFields.slice(file, extent.data_offset, extent.data_length)
        {records, state} = records(file, volume, bytes, extent.data_offset, path, state, [])
        {entries, state} = group(records, state, [])
        {children, state} = children(file, volume, entries, depth, state, [])
        state = %{state | entries: Enum.reverse(entries, state.entries)}
        walk(file, volume, children ++ queue, state)

      {:error, reason} ->
        walk(file, volume, queue, warn(state, reason))
    end
  end

  defp directory_allowed(_, _, depth, _, _) when depth > @max_depth,
    do: {:error, :iso_directory_depth_limit}

  defp directory_allowed(%{data_length: size}, _, _, state, _)
       when size > @max_dir or size > state.bytes_left, do: {:error, :iso_directory_bytes_limit}

  defp directory_allowed(%{data_length: size}, _, _, _, _) when size < 68,
    do: {:error, :invalid_iso_directory_extent}

  defp directory_allowed(_, %{external_volume: true}, _, _, _),
    do: {:error, :iso_external_directory_volume}

  defp directory_allowed(_, %{in_bounds: false}, _, _, _),
    do: {:error, :invalid_iso_directory_extent}

  defp directory_allowed(
         %{
           file_unit_size: unit,
           interleave_gap_size: gap,
           multi_extent: multi,
           associated: assoc
         },
         _,
         _,
         _,
         _
       )
       when unit != 0 or gap != 0 or multi or assoc,
       do: {:error, :unsupported_iso_directory_layout}

  defp directory_allowed(_, extent, _, state, key) do
    cond do
      rem(extent.data_offset, @sector) != 0 -> {:error, :unaligned_iso_directory}
      MapSet.member?(state.seen, key) -> {:error, :iso_directory_cycle_or_alias}
      true -> :ok
    end
  end

  defp records(_, _, <<>>, _, _, state, acc), do: {Enum.reverse(acc), state}

  defp records(_, _, _, _, _, %{records_left: 0} = state, acc),
    do: {Enum.reverse(acc), warn(state, :iso_directory_record_limit)}

  defp records(file, volume, <<0, _::binary>> = bytes, offset, path, state, acc) do
    skip = min(@sector - rem(offset, @sector), byte_size(bytes))
    <<padding::binary-size(skip), rest::binary>> = bytes

    if padding == :binary.copy(<<0>>, skip) do
      records(file, volume, rest, offset + skip, path, state, acc)
    else
      {Enum.reverse(acc), warn(state, :nonzero_iso_directory_padding)}
    end
  end

  defp records(file, volume, <<length, _::binary>> = bytes, offset, path, state, acc)
       when length >= 34 and length <= byte_size(bytes) and
              length <= @sector - rem(offset, @sector) do
    <<raw::binary-size(length), rest::binary>> = bytes
    state = %{state | records_left: state.records_left - 1}

    case ISORecord.parse(raw, volume.encoding, offset) do
      {:ok, %{special: special}} when not is_nil(special) ->
        records(file, volume, rest, offset + length, path, state, acc)

      {:ok, record} ->
        {entry, state} = describe(file, volume, record, path, state)
        records(file, volume, rest, offset + length, path, state, [entry | acc])

      {:error, reason} ->
        {Enum.reverse(acc), warn(state, reason)}
    end
  end

  defp records(_, _, _, _, _, state, acc),
    do: {Enum.reverse(acc), warn(state, :invalid_iso_directory_record_length)}

  defp validate_directory(file, volume, record, extent) do
    with {:ok, self} <- dot(file, extent.data_offset, volume),
         true <- self.extent_lba == record.extent_lba and self.data_length == record.data_length,
         {:ok, parent} <- directory_record(file, extent.data_offset + self.record_length, volume),
         true <-
           parent.special == :parent and parent.directory and
             self.record_length + parent.record_length <= record.data_length do
      :ok
    else
      _ -> {:error, :invalid_iso_directory_dot_records}
    end
  end

  defp describe(file, volume, record, parent, state) do
    {rr, state} = rr(file, volume, record, state)
    name = if rr && rr.name, do: rr.name, else: record.name
    path = if parent == "", do: name, else: parent <> "/" <> name

    {path, state} =
      if byte_size(path) <= @max_path,
        do: {path, state},
        else: {nil, warn(state, :iso_path_limit)}

    extent = ISOFields.extent(record, volume, byte_size(file))
    issues = ISOFields.path_issues(name)
    issues = if name in [".", ".."], do: [:iso_reserved_name | issues], else: issues

    section_valid =
      !record.multi_extent or rem(record.data_length, volume.logical_block_size) == 0

    state = Enum.reduce(record_issues(record, extent, section_valid), state, &warn(&2, &1))
    target = child_target(file, volume, rr)

    entry =
      record
      |> Map.delete(:system_use)
      |> Map.merge(%{
        name: name,
        path: path,
        parent_path: parent,
        kind: kind(record, rr),
        path_issues: issues,
        link_path_issues: if(rr && rr.symlink, do: ZIPFields.path_issues(rr.symlink), else: []),
        rock_ridge: rr,
        child_link_target: target,
        section_valid: section_valid,
        extents: [extent],
        extent_count: 1,
        record_offsets: [record.record_offset],
        complete_extent_chain: !record.multi_extent
      })

    {entry, state}
  end

  defp record_issues(record, extent, section_valid) do
    if(extent.in_bounds == false, do: [:iso_file_extent_out_of_bounds], else: []) ++
      if(section_valid, do: [], else: [:invalid_iso_multi_extent_section_size]) ++
      if(record.reserved_flags == 0, do: [], else: [:reserved_iso_directory_flags]) ++
      if(record.file_unit_size == 0 and record.interleave_gap_size != 0,
        do: [:invalid_iso_interleave_layout],
        else: []
      )
  end

  defp child_target(file, volume, %{child_link_lba: lba}) when is_integer(lba) do
    with {:ok, record} <- dot(file, lba * volume.logical_block_size, volume),
         true <-
           record.extent_lba == lba and
             record.volume_sequence_number == volume.volume_sequence_number do
      Map.delete(record, :system_use)
      |> Map.put(:extent, ISOFields.extent(record, volume, byte_size(file)))
    else
      _ -> nil
    end
  end

  defp child_target(_, _, _), do: nil

  defp rr(_, _, _, %{susp: nil} = state), do: {nil, state}

  defp rr(file, volume, record, state) do
    info =
      IsoRockRidge.parse(
        file,
        record.system_use,
        volume.logical_block_size,
        state.susp.skip_bytes,
        state.ce_left
      )

    {info, add_rr(state, info)}
  end

  defp add_rr(state, info) do
    state = %{state | ce_left: max(0, state.ce_left - info.continuation_bytes)}
    Enum.reduce(info.warnings, state, &warn(&2, &1))
  end

  defp kind(_, %{relocated: true}), do: :relocated_directory
  defp kind(_, %{symlink: link}) when is_binary(link), do: :symlink
  defp kind(_, %{child_link_lba: lba}) when is_integer(lba), do: :directory
  defp kind(%{directory: true}, _), do: :directory

  defp kind(_, %{posix: %{kind: kind}})
       when kind in [:symlink, :fifo, :character_device, :block_device, :socket], do: kind

  defp kind(_, _), do: :file

  defp group([], state, acc), do: {Enum.reverse(acc), state}

  defp group([%{multi_extent: true, directory: false} = first | rest], state, acc) do
    {entry, tail, state} = multi(first, rest, state)
    group(tail, state, [entry | acc])
  end

  defp group([entry | rest], state, acc), do: group(rest, state, [entry | acc])

  defp multi(entry, [next | rest] = tail, state) do
    if next.identifier == entry.identifier and next.directory == false and
         next.associated == entry.associated and
         next.volume_sequence_number == entry.volume_sequence_number do
      combined = merge_extent(entry, next)

      if next.multi_extent,
        do: multi(combined, rest, state),
        else: {finish_extent(combined), rest, state}
    else
      {finish_extent(entry), tail, warn(state, :incomplete_iso_multi_extent)}
    end
  end

  defp multi(entry, [], state),
    do: {finish_extent(entry), [], warn(state, :incomplete_iso_multi_extent)}

  defp merge_extent(entry, next) do
    %{
      entry
      | extents: next.extents ++ entry.extents,
        extent_count: entry.extent_count + 1,
        record_offsets: next.record_offsets ++ entry.record_offsets,
        data_length: entry.data_length + next.data_length,
        section_valid: entry.section_valid and next.section_valid,
        complete_extent_chain: !next.multi_extent and entry.section_valid and next.section_valid
    }
  end

  defp finish_extent(entry),
    do: %{
      entry
      | extents: Enum.reverse(entry.extents),
        record_offsets: Enum.reverse(entry.record_offsets)
    }

  defp children(_, _, [], _, state, acc), do: {Enum.reverse(acc), state}

  defp children(file, volume, [%{kind: :directory, path: path} = entry | rest], depth, state, acc)
       when is_binary(path) do
    case child(file, volume, entry) do
      {:ok, record} ->
        children(file, volume, rest, depth, state, [{record, path, depth + 1} | acc])

      {:error, reason} ->
        children(file, volume, rest, depth, warn(state, reason), acc)
    end
  end

  defp children(file, volume, [_ | rest], depth, state, acc),
    do: children(file, volume, rest, depth, state, acc)

  defp child(_, _, %{rock_ridge: %{child_link_lba: lba}, child_link_target: target})
       when is_integer(lba) do
    if target, do: {:ok, target}, else: {:error, :invalid_iso_rock_ridge_child_link}
  end

  defp child(_, _, %{directory: true} = entry), do: {:ok, entry}
  defp child(_, _, _), do: {:error, :invalid_iso_directory_type}

  defp dot(file, offset, volume) do
    case directory_record(file, offset, volume) do
      {:ok, %{directory: true, special: :self} = record} -> {:ok, record}
      _ -> :error
    end
  end

  defp directory_record(file, offset, volume) do
    with <<length>> when length >= 34 and length <= @sector - rem(offset, @sector) <-
           ZIPFields.slice(file, offset, 1),
         bytes when is_binary(bytes) <- ZIPFields.slice(file, offset, length) do
      ISORecord.parse(bytes, volume.encoding, offset)
    else
      _ -> :error
    end
  end

  defp stats(entries, state) do
    %{
      entry_count: length(entries),
      files: Enum.count(entries, &(&1.kind == :file)),
      directories: Enum.count(entries, &(&1.kind == :directory)),
      symlinks: Enum.count(entries, &(&1.kind == :symlink)),
      relocated_directories: Enum.count(entries, &(&1.kind == :relocated_directory)),
      associated_files: Enum.count(entries, & &1.associated),
      multi_extent_files: Enum.count(entries, &(&1.extent_count > 1)),
      file_bytes: Enum.sum(for e <- entries, e.kind == :file, do: e.data_length),
      directory_records_read: @max_records - state.records_left,
      directories_read: @max_dirs - state.dirs_left,
      directory_bytes_read: @max_dir_bytes - state.bytes_left,
      continuation_bytes_read: @max_ce - state.ce_left,
      unsafe_paths: Enum.count(entries, &(&1.path_issues != [])),
      unsafe_links: Enum.count(entries, &(&1.link_path_issues != []))
    }
  end

  defp warn(state, reason) do
    state = %{state | complete: false}

    if reason in state.warnings or length(state.warnings) >= 128,
      do: state,
      else: %{state | warnings: [reason | state.warnings]}
  end
end
