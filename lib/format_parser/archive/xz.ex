defmodule FormatParser.Archive.XZ do
  @moduledoc """
  Bounded backwards XZ stream/index inventory. Uses validated Index records
  to locate blocks, not magic-byte scanning or file payload expansion.
  """
  alias FormatParser.Archive
  alias FormatParser.Archive.{XZBlock, XZFields, ZIPFields}

  @max_streams 1024
  @max_blocks 8192
  @max_indexes 4 * 1024 * 1024
  @max_padding 4 * 1024 * 1024
  @max_verified 4 * 1024 * 1024

  @doc "Reads XZ metadata from supplied bytes without exposing original file data."
  @spec parse(binary()) :: Archive.t()
  def parse(bytes) do
    initial = %{
      offset: byte_size(bytes),
      streams: [],
      stream_count: 0,
      block_count: 0,
      index_bytes: 0,
      padding_bytes: 0,
      verify_left: @max_verified,
      warnings: [],
      complete: false
    }

    state = walk(bytes, initial)

    first_header =
      case XZFields.header(bytes, 0) do
        {:ok, header} -> header
        {:error, _} -> nil
      end

    streams = state.streams

    %Archive{
      format: :xz,
      intrinsics: %{
        first_header: first_header,
        streams: streams,
        statistics: stats(streams),
        padding_bytes: state.padding_bytes,
        complete: state.complete and Enum.all?(streams, & &1.complete),
        integrity_verified: state.complete and verified?(streams),
        warnings: Enum.reverse(state.warnings),
        unparsed_prefix_bytes: state.offset,
        payload_extracted: false
      }
    }
  end

  defp walk(_, %{offset: 0} = state), do: %{state | complete: true}

  defp walk(_, %{stream_count: count} = state) when count >= @max_streams,
    do: warn(state, :xz_stream_limit)

  defp walk(file, state) do
    case padding(file, state.offset, @max_padding - state.padding_bytes, 0) do
      {:ok, finish, padding} ->
        state = %{state | offset: finish, padding_bytes: state.padding_bytes + padding}
        stream(file, state, padding)

      {:error, reason} ->
        warn(state, reason)
    end
  end

  defp padding(file, finish, budget, count) when finish >= 4 do
    case ZIPFields.slice(file, finish - 4, 4) do
      <<0::32>> when budget >= 4 -> padding(file, finish - 4, budget - 4, count + 4)
      <<0::32>> -> {:error, :xz_stream_padding_limit}
      _ -> {:ok, finish, count}
    end
  end

  defp padding(_, finish, _, count), do: {:ok, finish, count}

  defp stream(_, %{offset: 0} = state, _), do: warn(state, :missing_xz_stream_header)

  defp stream(file, state, padding) do
    case XZFields.footer(file, state.offset) do
      {:ok, footer} -> index(file, state, footer, padding)
      {:error, reason} -> warn(state, reason)
    end
  end

  defp index(file, state, footer, padding) do
    index_offset = footer.footer_offset - footer.index_size

    with true <- footer.index_size <= @max_indexes - state.index_bytes,
         bytes when is_binary(bytes) <- ZIPFields.slice(file, index_offset, footer.index_size),
         {:ok, index} <- XZFields.index(bytes, @max_blocks - state.block_count),
         {:ok, header} <- matching_header(file, index_offset, index, footer) do
      collect(file, state, header, footer, index, index_offset, padding)
    else
      false -> warn(state, :xz_index_budget)
      nil -> warn(state, :invalid_xz_index_extent)
      {:error, reason} -> warn(state, reason)
    end
  end

  defp matching_header(file, index_offset, index, footer) do
    block_bytes = Enum.sum(Enum.map(index.records, & &1.padded_size))
    start = index_offset - block_bytes - 12

    with true <- start >= 0,
         {:ok, header} <- XZFields.header(file, start),
         true <- header.flags == footer.flags do
      {:ok, header}
    else
      false -> {:error, :xz_stream_flags_or_extent_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  defp collect(file, state, header, footer, index, index_offset, padding) do
    {blocks, budget} =
      blocks(file, header.offset + 12, index.records, header, state.verify_left, [])

    complete = Enum.all?(blocks, & &1.complete)
    warnings = Enum.uniq(Enum.flat_map(blocks, & &1.warnings))

    warnings =
      if header.check_type == :unknown, do: [:unsupported_xz_check | warnings], else: warnings

    stream =
      Map.merge(
        Map.merge(header, footer),
        Map.merge(Map.delete(index, :records), %{
          index_offset: index_offset,
          end_offset: state.offset,
          stream_size: state.offset - header.offset,
          padding_after: padding,
          blocks: blocks,
          complete: complete,
          warnings: warnings,
          compressed_size: compressed_size(blocks),
          uncompressed_size: Enum.sum(Enum.map(index.records, & &1.uncompressed_size))
        })
      )

    state = %{
      state
      | offset: header.offset,
        streams: [stream | state.streams],
        stream_count: state.stream_count + 1,
        block_count: state.block_count + index.record_count,
        index_bytes: state.index_bytes + footer.index_size,
        verify_left: budget
    }

    state = Enum.reduce(warnings, state, &warn(&2, &1))
    walk(file, state)
  end

  defp blocks(_, _, [], _, budget, acc), do: {Enum.reverse(acc), budget}

  defp blocks(file, offset, [record | records], header, budget, acc) do
    {block, budget} = XZBlock.parse(file, offset, record, header, budget)
    blocks(file, offset + record.padded_size, records, header, budget, [block | acc])
  end

  defp compressed_size(blocks) do
    if Enum.all?(blocks, &is_integer(Map.get(&1, :compressed_size))),
      do: Enum.sum(Enum.map(blocks, & &1.compressed_size))
  end

  defp stats(streams) do
    blocks = Enum.flat_map(streams, & &1.blocks)
    compressed = Enum.sum(Enum.map(blocks, &(Map.get(&1, :compressed_size) || 0)))
    unpacked = Enum.sum(Enum.map(blocks, & &1.uncompressed_size))

    %{
      stream_count: length(streams),
      block_count: length(blocks),
      stream_bytes: Enum.sum(Enum.map(streams, & &1.stream_size)),
      known_compressed_bytes: compressed,
      declared_uncompressed_bytes: unpacked,
      decoded_size_verified_blocks:
        Enum.count(blocks, &(Map.get(&1, :decoded_size_valid) == true)),
      integrity_checked_blocks: Enum.count(blocks, &(&1.check_valid == true)),
      compression_ratio:
        if(Enum.all?(blocks, &is_integer(Map.get(&1, :compressed_size))),
          do: ZIPFields.ratio(compressed, unpacked)
        )
    }
  end

  defp verified?([]), do: false

  defp verified?(streams),
    do:
      Enum.all?(
        streams,
        &(&1.complete and Enum.all?(&1.blocks, fn block -> block.check_valid == true end))
      )

  defp warn(state, issue) do
    if issue in state.warnings or length(state.warnings) >= 128,
      do: state,
      else: %{state | warnings: [issue | state.warnings]}
  end
end
