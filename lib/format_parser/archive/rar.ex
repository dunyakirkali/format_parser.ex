defmodule FormatParser.Archive.RAR do
  @moduledoc """
  Bounded single-volume RAR4/RAR5 header inventory. Checks header CRCs,
  skips file data and never extracts, decrypts or follows references.
  """
  alias FormatParser.Archive
  alias FormatParser.Archive.{RAR4, RAR5, ZIPFields}
  @block_limit 8192
  @header_budget 16 * 1024 * 1024
  @extra_budget 16_384

  @doc "Parses a RAR archive with an exact supported signature."
  @spec parse(binary()) :: Archive.t()
  def parse(<<"Rar!", 0x1A, 0x07, 0, _::binary>> = file), do: parse(file, 4, 7, RAR4)
  def parse(<<"Rar!", 0x1A, 0x07, 1, 0, _::binary>> = file), do: parse(file, 5, 8, RAR5)

  defp parse(file, version, offset, parser) do
    state = %{
      blocks: [],
      warnings: [],
      header_bytes: 0,
      extra_count: 0,
      count: 0,
      offset: offset,
      complete: false,
      headers_encrypted: false,
      main_seen: false,
      comment_seen: false,
      file_seen: false
    }

    state = walk(file, parser, state)
    blocks = Enum.reverse(state.blocks)
    entries = for %{type: :file} = block <- blocks, do: entry(block)
    services = for %{type: :service} = block <- blocks, do: entry(block)

    %Archive{
      format: :rar,
      intrinsics: %{
        version: version,
        archive: find_details(blocks, :main),
        end: find_details(blocks, :end),
        encryption: find_details(blocks, :encryption),
        headers_encrypted: state.headers_encrypted,
        complete: state.complete,
        blocks: blocks,
        entries: entries,
        services: services,
        statistics: stats(entries),
        warnings: Enum.reverse(state.warnings),
        unparsed_bytes: byte_size(file) - state.offset,
        file_payloads_read: false
      }
    }
  end

  defp find_details(blocks, type) do
    case Enum.find(blocks, &(&1.type == type)) do
      nil -> nil
      block -> block.details
    end
  end

  defp walk(_, _, %{count: count} = state) when count >= @block_limit,
    do: warn(state, :rar_block_limit)

  defp walk(_, _, %{header_bytes: bytes} = state) when bytes >= @header_budget,
    do: warn(state, :rar_header_budget)

  defp walk(file, _, %{offset: offset} = state) when offset == byte_size(file),
    do: warn(state, :missing_rar_end)

  defp walk(file, parser, state) do
    case parser.block(file, state.offset) do
      {:ok, block} -> accept(file, parser, state, block)
      {:error, reason} -> warn(state, reason)
    end
  end

  defp accept(_, _, %{main_seen: false} = state, %{type: type})
       when type not in [:main, :encryption], do: warn(state, :missing_rar_main)

  defp accept(_, _, %{main_seen: true} = state, %{type: :main}),
    do: warn(state, :duplicate_rar_main)

  defp accept(_, _, state, %{details: %{invalid: true}}),
    do: warn(state, :invalid_rar_header_fields)

  defp accept(file, parser, state, block) do
    if state.header_bytes + block.header_size > @header_budget or
         state.extra_count + length(block.extras) > @extra_budget do
      warn(state, :rar_metadata_budget)
    else
      store(file, parser, state, block)
    end
  end

  defp store(file, parser, state, block) do
    data_offset = state.offset + block.header_size
    finish = data_offset + block.data_size
    in_bounds = finish <= byte_size(file)
    block = Map.merge(block, %{data_offset: data_offset, data_in_bounds: in_bounds})

    block =
      if state.comment_seen or state.file_seen or parser != RAR5,
        do: block,
        else: service_comment(file, block)

    state = %{
      state
      | blocks: [block | state.blocks],
        count: state.count + 1,
        header_bytes: state.header_bytes + block.header_size,
        extra_count: state.extra_count + length(block.extras),
        main_seen: state.main_seen or block.type == :main,
        file_seen: state.file_seen or block.type == :file,
        comment_seen: state.comment_seen or Map.has_key?(block, :plaintext_comment),
        offset: min(finish, byte_size(file))
    }

    state = Enum.reduce(block.warnings, state, &warn(&2, &1))
    advance(file, parser, state, block)
  end

  defp advance(_, _, state, %{data_in_bounds: false}), do: warn(state, :truncated_rar_data)

  defp advance(_, _, state, %{type: :encryption}),
    do: warn(%{state | headers_encrypted: true}, :encrypted_rar_headers)

  defp advance(_, _, state, %{type: :main, details: %{headers_encrypted: true}}),
    do: warn(%{state | headers_encrypted: true}, :encrypted_rar_headers)

  defp advance(_, _, state, %{type: :end}), do: %{state | complete: true}

  defp advance(_, _, state, %{type: :unknown, skip_unknown: false}),
    do: warn(state, :unknown_rar_block)

  defp advance(file, parser, state, _), do: walk(file, parser, state)

  # Only an explicitly typed CMT service record may carry a plaintext comment.
  defp service_comment(
         file,
         %{
           type: :service,
           details: %{name: "CMT", compression: %{method: :stored}, uncompressed_size: size}
         } = block
       )
       when is_integer(size) and size <= 65_536 do
    if size == block.data_size and block.data_in_bounds and !block.split_before and
         !block.split_after and !encrypted?(block) do
      bytes = ZIPFields.slice(file, block.data_offset, size)
      Map.put(block, :plaintext_comment, checked_comment(bytes, block.details.crc32))
    else
      block
    end
  end

  defp service_comment(_, block), do: block

  defp checked_comment(bytes, crc) do
    if is_integer(crc) and :erlang.crc32(bytes) == crc and String.valid?(bytes),
      do: :binary.copy(bytes)
  end

  defp entry(block) do
    details = block.details

    redirect =
      Enum.find_value(block.extras, fn extra ->
        if extra.details.kind == :redirection, do: extra.details
      end)

    kind =
      case redirect do
        %{type: type} when type in [:unix_symlink, :windows_symlink, :junction] -> :symlink
        %{type: :hardlink} -> :hardlink
        _ -> details.attributes.kind
      end

    Map.merge(details, %{
      kind: kind,
      compressed_size: block.data_size,
      encrypted: encrypted?(block),
      split_before: block.split_before,
      split_after: block.split_after,
      data_in_bounds: block.data_in_bounds,
      header_offset: block.offset,
      data_offset: block.data_offset,
      extras: block.extras,
      crc_scope: if(block.split_after, do: :packed_part, else: :unpacked),
      crc_verified: false,
      compression_ratio:
        if(!block.split_before and !block.split_after,
          do: ZIPFields.ratio(block.data_size, details.uncompressed_size)
        ),
      redirection: redirect
    })
  end

  defp encrypted?(block),
    do: Map.get(block.details, :encrypted, false) or Enum.any?(block.extras, &(&1.id == 1))

  defp stats(entries) do
    totals =
      Enum.reduce(
        entries,
        %{
          entry_count: 0,
          files: 0,
          directories: 0,
          links: 0,
          other: 0,
          encrypted: 0,
          split: 0,
          compressed_bytes: 0,
          known_uncompressed_bytes: 0,
          unknown_size_entries: 0
        },
        &count/2
      )

    ratio =
      if totals.split == 0 and totals.unknown_size_entries == 0,
        do: ZIPFields.ratio(totals.compressed_bytes, totals.known_uncompressed_bytes)

    Map.put(totals, :compression_ratio, ratio)
  end

  defp count(entry, totals) do
    key = count_kind(entry.kind)

    totals
    |> Map.update!(:entry_count, &(&1 + 1))
    |> Map.update!(key, &(&1 + 1))
    |> Map.update!(:encrypted, &(&1 + if(entry.encrypted, do: 1, else: 0)))
    |> Map.update!(:split, &(&1 + if(entry.split_before or entry.split_after, do: 1, else: 0)))
    |> Map.update!(:compressed_bytes, &(&1 + entry.compressed_size))
    |> Map.update!(:known_uncompressed_bytes, &(&1 + (entry.uncompressed_size || 0)))
    |> Map.update!(
      :unknown_size_entries,
      &(&1 + if(is_nil(entry.uncompressed_size), do: 1, else: 0))
    )
  end

  defp count_kind(:file), do: :files
  defp count_kind(:directory), do: :directories
  defp count_kind(kind) when kind in [:symlink, :hardlink], do: :links
  defp count_kind(_), do: :other

  defp warn(%{warnings: warnings} = state, reason) do
    if length(warnings) < 256, do: %{state | warnings: [reason | warnings]}, else: state
  end
end
