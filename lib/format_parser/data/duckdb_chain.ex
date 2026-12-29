defmodule FormatParser.Data.DuckDBChain do
  @moduledoc "Bounded, checksum-verified DuckDB metadata subblock chains for known storage layouts."
  import Bitwise
  alias FormatParser.Data.DuckDBHeader
  @invalid 0xFFFFFFFFFFFFFFFF
  @mask 0x00FFFFFFFFFFFFFF
  @max_subblocks 2048
  @max_blocks 64
  @max_bytes 8 * 1024 * 1024

  @doc "Reads metadata subblocks by packed block/slot pointer, never follows arbitrary data blocks."
  @spec read(binary(), map(), non_neg_integer(), map() | nil) ::
          {:ok, binary(), map()} | {:error, atom(), map()}
  def read(file, header, pointer, allocation \\ nil) do
    size = div(div(header.block_allocation_size - header.block_header_size, 64), 8) * 8
    state = %{seen: %{}, blocks: %{}, parts: [], refs: [], bytes: 0, subblock_size: size}
    walk(file, header, pointer, allocation, state)
  end

  @doc "Returns the block ID and metadata slot of a packed pointer, or nil for the sentinel."
  @spec pointer(non_neg_integer()) :: map() | nil
  def pointer(@invalid), do: nil
  def pointer(raw), do: %{packed: raw, block_id: raw &&& @mask, slot: raw >>> 56}

  defp walk(_, _, @invalid, _, state),
    do: {:ok, state.parts |> Enum.reverse() |> IO.iodata_to_binary(), inventory(state, true)}

  defp walk(file, header, raw, allocation, state) do
    ptr = pointer(raw)

    with :ok <- allowed?(ptr, header, allocation, state),
         {:ok, block, state} <- verified_block(file, header, ptr.block_id, state),
         <<next::little-64, payload::binary>> <-
           binary_part(block, ptr.slot * state.subblock_size, state.subblock_size) do
      ref =
        Map.merge(ptr, %{
          next: pointer(next),
          payload_bytes: byte_size(payload),
          checksum_verified: true
        })

      next_state = %{
        state
        | seen: Map.put(state.seen, raw, true),
          parts: [payload | state.parts],
          refs: [ref | state.refs],
          bytes: state.bytes + byte_size(payload)
      }

      walk(file, header, next, allocation, next_state)
    else
      {:error, issue} -> {:error, issue, inventory(state, false)}
      _ -> {:error, :duckdb_invalid_metadata_subblock, inventory(state, false)}
    end
  end

  defp allowed?(ptr, header, allocation, state) do
    cond do
      ptr.block_id >= header.block_count or ptr.block_id >= header.physical_block_count or
          ptr.slot >= 64 ->
        {:error, :duckdb_metadata_pointer_out_of_bounds}

      Map.has_key?(state.seen, ptr.packed) ->
        {:error, :duckdb_metadata_cycle}

      map_size(state.seen) >= @max_subblocks or
          state.bytes + state.subblock_size - 8 > @max_bytes ->
        {:error, :duckdb_metadata_chain_limit}

      not allocated?(allocation, ptr) ->
        {:error, :duckdb_unallocated_metadata_pointer}

      true ->
        :ok
    end
  end

  defp allocated?(nil, _), do: true

  defp allocated?(allocation, ptr) do
    case Map.fetch(allocation, ptr.block_id) do
      {:ok, bitmap} -> (bitmap &&& 1 <<< ptr.slot) == 0
      :error -> false
    end
  end

  defp verified_block(file, header, id, state) do
    case Map.fetch(state.blocks, id) do
      {:ok, bytes} -> {:ok, bytes, state}
      :error -> load_block(file, header, id, state)
    end
  end

  defp load_block(_, _, _, %{blocks: blocks}) when map_size(blocks) >= @max_blocks,
    do: {:error, :duckdb_metadata_block_limit}

  defp load_block(file, header, id, state) do
    offset = header.block_start + id * header.block_allocation_size

    if offset + header.block_allocation_size <= byte_size(file) do
      <<checksum::little-64, bytes::binary>> =
        binary_part(file, offset, header.block_allocation_size)

      if DuckDBHeader.checksum(bytes) == checksum do
        {:ok, bytes, %{state | blocks: Map.put(state.blocks, id, bytes)}}
      else
        {:error, :duckdb_metadata_block_checksum}
      end
    else
      {:error, :duckdb_truncated_metadata_block}
    end
  end

  defp inventory(state, complete),
    do: %{
      complete: complete,
      subblock_size: state.subblock_size,
      subblock_count: length(state.refs),
      physical_block_count: map_size(state.blocks),
      payload_bytes: state.bytes,
      subblocks: Enum.reverse(state.refs)
    }
end
