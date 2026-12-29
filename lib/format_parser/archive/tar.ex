defmodule FormatParser.Archive.Tar do
  @moduledoc """
  Bounded TAR header and metadata-extension inventory. Never opens member
  paths or reads/extracts ordinary file payloads.
  """
  alias FormatParser.Archive
  alias FormatParser.Archive.{TarEntry, TarFields, TarHeader, TarPax, TarSparse, ZIPFields}

  @max_headers 8192
  @max_metadata 4 * 1024 * 1024
  @max_extension 1024 * 1024
  @max_padding 4 * 1024 * 1024
  @zero <<0::4096>>
  @extension_types [:pax_local, :pax_global, :gnu_long_name, :gnu_long_link]

  @doc "Reads TAR metadata from the supplied bytes without extraction."
  @spec parse(binary()) :: Archive.t()
  def parse(bytes) do
    state = %{
      offset: 0,
      entries: [],
      extensions: [],
      header_count: 0,
      metadata_bytes: 0,
      global: %{},
      local: %{},
      local_records: [],
      long_name: nil,
      long_link: nil,
      warnings: [],
      complete: false,
      end_marker_offset: nil,
      padding_bytes: 0
    }

    state = walk(bytes, state)
    entries = Enum.reverse(state.entries)
    extensions = Enum.reverse(state.extensions)

    %Archive{
      format: :tar,
      intrinsics: %{
        entries: entries,
        extensions: extensions,
        statistics: stats(entries, extensions),
        complete: state.complete,
        end_marker_offset: state.end_marker_offset,
        padding_bytes: state.padding_bytes,
        unparsed_bytes: byte_size(bytes) - state.offset,
        warnings: Enum.reverse(state.warnings),
        payloads_extracted: false,
        file_payloads_read: false
      }
    }
  end

  defp walk(file, state) do
    case ZIPFields.slice(file, state.offset, 512) do
      nil -> warn(state, :missing_or_truncated_tar_end)
      @zero -> ending(file, state)
      bytes -> read_header(file, state, bytes)
    end
  end

  defp read_header(_, %{header_count: count} = state, _) when count >= @max_headers,
    do: warn(state, :tar_header_limit)

  defp read_header(file, state, raw) do
    case TarHeader.parse(raw, state.offset) do
      {:ok, header} ->
        state = %{state | header_count: state.header_count + 1}

        if header.type in @extension_types,
          do: extension(file, state, header),
          else: member(file, state, raw, header)

      {:error, reason} ->
        warn(state, reason)
    end
  end

  defp extension(file, state, header) do
    size = header.size
    offset = header.header_offset + 512
    finish = offset + TarFields.padded(size)

    if size <= @max_extension and size <= @max_metadata - state.metadata_bytes do
      extension_data(file, state, header, offset, finish)
    else
      warn(state, :tar_metadata_budget)
    end
  end

  defp extension_data(file, state, header, offset, finish) do
    base = %{
      type: header.type,
      header_offset: header.header_offset,
      data_offset: offset,
      size: header.size,
      end_offset: finish,
      header_checksum: header.header_checksum,
      complete: finish <= byte_size(file)
    }

    if base.complete,
      do: decoded_extension(file, state, base),
      else: partial_extension(state, base, :truncated_tar_metadata_extension)
  end

  defp decoded_extension(file, state, base) do
    data = ZIPFields.slice(file, base.data_offset, base.size)

    case decode_extension(state, base.type, data) do
      {:ok, state, details, issues} ->
        pad_offset = base.data_offset + base.size
        pad = ZIPFields.slice(file, pad_offset, base.end_offset - pad_offset)
        issues = if zero?(pad), do: issues, else: [:nonzero_tar_metadata_padding | issues]
        extension = Map.merge(base, %{details: details, warnings: issues})

        state = %{
          state
          | extensions: [extension | state.extensions],
            offset: base.end_offset,
            metadata_bytes: state.metadata_bytes + base.size
        }

        walk(file, Enum.reduce(issues, state, &warn(&2, &1)))

      {:error, reason} ->
        partial_extension(state, base, reason)
    end
  end

  defp partial_extension(state, base, reason) do
    extension = Map.merge(base, %{complete: false, warnings: [reason]})
    warn(%{state | extensions: [extension | state.extensions]}, reason)
  end

  defp decode_extension(state, type, data) when type in [:pax_local, :pax_global] do
    with {:ok, pax} <- TarPax.parse(data), do: apply_pax(state, type, pax)
  end

  defp decode_extension(state, type, data) when byte_size(data) <= 4097 do
    {value, encoding} = TarFields.text(data)

    if byte_size(value) <= 8192 and value != "" do
      key = if type == :gnu_long_name, do: :long_name, else: :long_link
      metadata = %{value: value, encoding: encoding}
      {:ok, Map.put(state, key, metadata), metadata, []}
    else
      {:error, :invalid_gnu_tar_long_text}
    end
  end

  defp decode_extension(_, _, _), do: {:error, :tar_long_text_limit}

  defp apply_pax(state, :pax_global, pax) do
    {:ok, %{state | global: merge_values(state.global, pax.values)}, pax, pax.warnings}
  end

  defp apply_pax(state, :pax_local, pax) do
    if length(state.local_records) + length(pax.records) <= 8192 do
      {:ok,
       %{
         state
         | local: Map.merge(state.local, pax.values),
           local_records: Enum.reverse(pax.records, state.local_records)
       }, pax, pax.warnings}
    else
      {:error, :tar_pax_pending_record_limit}
    end
  end

  defp merge_values(global, local) do
    Enum.reduce(local, global, fn
      {key, ""}, acc -> Map.delete(acc, key)
      {key, value}, acc -> Map.put(acc, key, value)
    end)
  end

  defp member(file, state, raw, header) do
    values = merge_values(state.global, state.local)
    pax = %{values: values, records: Enum.reverse(state.local_records)}

    with {:ok, entry} <- TarEntry.apply(header, values, state.long_name, state.long_link),
         {:ok, sparse, offset, extensions} <- sparse(file, state, raw, entry, pax) do
      store_member(file, state, entry, sparse, offset, extensions)
    else
      {:error, reason} -> warn(state, reason)
    end
  end

  defp sparse(file, state, raw, %{type: :gnu_sparse, format_variant: :gnu} = entry, _) do
    with {:ok, sparse, offset, count} <-
           TarSparse.parse(file, raw, entry, @max_headers - state.header_count),
         true <- sparse.stored_size == entry.archive_data_size do
      {:ok, sparse, offset, count}
    else
      false -> {:error, :tar_sparse_stored_size_mismatch}
      error -> error
    end
  end

  defp sparse(_, _, _, %{type: :gnu_sparse}, _), do: {:error, :unsupported_tar_sparse_header}

  defp sparse(file, state, _, entry, pax) do
    offset = entry.header_offset + 512

    prefix =
      sparse_prefix(
        file,
        offset,
        entry.archive_data_size,
        pax.values,
        @max_metadata - state.metadata_bytes
      )

    case TarPax.sparse(pax, prefix, entry.archive_data_size) do
      :none -> {:ok, nil, offset, 0}
      {:ok, info} -> {:ok, info, offset, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sparse_prefix(file, offset, size, %{"GNU.sparse.major" => major}, budget) do
    case TarPax.uint(major) do
      {:ok, 1} ->
        ZIPFields.slice(
          file,
          offset,
          min(min(size, byte_size(file) - offset), min(budget, 256 * 1024))
        ) || <<>>

      _ ->
        <<>>
    end
  end

  defp sparse_prefix(_, _, _, _, _), do: <<>>

  defp store_member(file, state, entry, sparse, offset, extensions) do
    size = entry.archive_data_size
    data_end = offset + size
    finish = offset + TarFields.padded(size)
    in_bounds = data_end <= byte_size(file)
    padding_in_bounds = finish <= byte_size(file)

    result =
      Map.merge(entry, %{
        sparse: sparse,
        stored_size: if(sparse, do: sparse.stored_size, else: size),
        logical_size: logical_size(entry, sparse),
        data_offset: offset + if(sparse, do: sparse.map_bytes, else: 0),
        archive_data_offset: offset,
        data_end_offset: data_end,
        end_offset: finish,
        padded_size: TarFields.padded(size),
        data_in_bounds: in_bounds,
        padding_in_bounds: padding_in_bounds,
        payload_checksum_verified: false
      })

    issues = member_issues(file, result, data_end, finish)
    entry = Map.put(result, :warnings, Enum.uniq(entry.warnings ++ issues))

    state = %{
      state
      | entries: [entry | state.entries],
        header_count: state.header_count + extensions,
        metadata_bytes: state.metadata_bytes + if(sparse, do: sparse.map_bytes, else: 0),
        local: %{},
        local_records: [],
        long_name: nil,
        long_link: nil,
        offset: min(finish, byte_size(file))
    }

    state = Enum.reduce(entry.warnings, state, &warn(&2, &1))
    if in_bounds and padding_in_bounds, do: walk(file, state), else: state
  end

  defp logical_size(_, %{logical_size: size}), do: size

  defp logical_size(%{type: type, archive_data_size: size}, nil)
       when type in [:regular, :contiguous], do: size

  defp logical_size(%{type: type}, nil)
       when type in [
              :directory,
              :symlink,
              :hardlink,
              :character_device,
              :block_device,
              :fifo,
              :gnu_volume
            ],
       do: 0

  defp logical_size(_, _), do: nil

  defp member_issues(_, %{data_in_bounds: false}, _, _), do: [:truncated_tar_member_data]
  defp member_issues(_, %{padding_in_bounds: false}, _, _), do: [:truncated_tar_member_padding]

  defp member_issues(file, entry, data_end, finish) do
    padding = ZIPFields.slice(file, data_end, finish - data_end)
    pad_issue = if zero?(padding), do: [], else: [:nonzero_tar_member_padding]

    pad_issue ++
      if(
        entry.type in [:directory, :symlink, :hardlink, :character_device, :block_device, :fifo] and
          entry.archive_data_size != 0,
        do: [:nonzero_tar_special_member_size],
        else: []
      )
  end

  defp ending(file, state) do
    case ZIPFields.slice(file, state.offset + 512, 512) do
      @zero -> finish_archive(file, state)
      _ -> warn(state, :missing_second_tar_end_block)
    end
  end

  defp finish_archive(file, state) do
    offset = state.offset + 1024
    bytes = binary_part(file, offset, byte_size(file) - offset)
    {padding, rest} = trailing_padding(bytes, @max_padding, 0)

    state = %{
      state
      | offset: offset + padding,
        end_marker_offset: state.offset,
        padding_bytes: padding
    }

    cond do
      rest != <<>> ->
        warn(
          state,
          if(padding >= @max_padding,
            do: :tar_padding_limit,
            else: :unexpected_tar_trailing_bytes
          )
        )

      rem(padding, 512) != 0 ->
        warn(state, :unaligned_tar_padding)

      pending?(state) ->
        warn(state, :orphaned_tar_metadata_extension)

      true ->
        %{state | complete: true}
    end
  end

  defp trailing_padding(<<0::4096, rest::binary>>, budget, count) when budget >= 512,
    do: trailing_padding(rest, budget - 512, count + 512)

  defp trailing_padding(<<0, rest::binary>>, budget, count) when budget > 0,
    do: trailing_padding(rest, budget - 1, count + 1)

  defp trailing_padding(bytes, _, count), do: {count, bytes}
  defp zero?(<<>>), do: true
  defp zero?(<<0::64, rest::binary>>), do: zero?(rest)
  defp zero?(<<0, rest::binary>>), do: zero?(rest)
  defp zero?(_), do: false

  defp pending?(state),
    do: state.local_records != [] or not is_nil(state.long_name) or not is_nil(state.long_link)

  defp stats(entries, extensions) do
    %{
      entry_count: length(entries),
      extension_count: length(extensions),
      files: Enum.count(entries, &(&1.type in [:regular, :contiguous, :gnu_sparse])),
      directories: Enum.count(entries, &(&1.type == :directory)),
      symlinks: Enum.count(entries, &(&1.type == :symlink)),
      hardlinks: Enum.count(entries, &(&1.type == :hardlink)),
      devices: Enum.count(entries, &(&1.type in [:character_device, :block_device])),
      sparse_files: Enum.count(entries, &(not is_nil(&1.sparse))),
      unsafe_paths: Enum.count(entries, &(&1.path_issues != [])),
      unsafe_links: Enum.count(entries, &(&1.link_path_issues != [])),
      stored_data_bytes: Enum.sum(Enum.map(entries, & &1.stored_size)),
      archived_data_bytes: Enum.sum(Enum.map(entries, & &1.archive_data_size)),
      known_logical_bytes: Enum.sum(Enum.map(entries, &(&1.logical_size || 0))),
      unknown_logical_sizes: Enum.count(entries, &is_nil(&1.logical_size))
    }
  end

  defp warn(state, issue) do
    if issue in state.warnings or length(state.warnings) >= 128,
      do: state,
      else: %{state | warnings: [issue | state.warnings]}
  end
end
