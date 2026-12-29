defmodule FormatParser.Data.SQLiteSchema do
  @moduledoc "Bounded table b-tree traversal exclusively from the sqlite_schema root page."
  alias FormatParser.Data.{SQLiteHeader, SQLitePage, SQLiteRecord}
  @max_pages 1024
  @max_overflow 4096
  @max_records 8192
  @max_freeblocks 8192
  @max_payload 1024 * 1024
  @max_total 8 * 1024 * 1024
  @max_depth 32

  @doc "Inventories sqlite_schema only, with bounded overflow reassembly and page reuse checks."
  @spec parse(binary(), map(), MapSet.t()) :: map()
  def parse(file, header, free_pages) do
    state = %{
      pages: [],
      visited: MapSet.new(),
      overflow: MapSet.new(),
      rows: [],
      records: 0,
      freeblock_count: 0,
      bytes_left: @max_total,
      leaf_depth: nil,
      last_rowid: nil,
      warnings: [],
      free_pages: free_pages
    }

    state = walk(file, header, [{1, 0}], state)

    %{
      objects: Enum.reverse(state.rows),
      object_count: length(state.rows),
      pages: Enum.reverse(state.pages),
      schema_page_count: MapSet.size(state.visited),
      overflow_page_count: MapSet.size(state.overflow),
      overflow_pages: Enum.sort(MapSet.to_list(state.overflow)),
      payload_bytes_examined: @max_total - state.bytes_left,
      complete: state.warnings == [],
      warnings: Enum.reverse(state.warnings),
      visited_pages: MapSet.union(state.visited, state.overflow)
    }
  end

  defp walk(_, _, [], state), do: state

  defp walk(file, header, [{number, depth} | rest], state) do
    with :ok <- page_allowed?(number, depth, state),
         {:ok, page, bytes} <- SQLitePage.parse(file, header, number),
         :ok <- kind_allowed?(page, depth, state),
         {:ok, freeblocks} <- SQLitePage.freeblocks(bytes, page),
         :ok <- freeblock_budget(state, freeblocks),
         {:ok, result, children, spans} <-
           cells(file, header, Map.put(page, :depth, depth), bytes, state),
         true <- disjoint?(spans, freeblocks) do
      clean =
        Map.drop(page, [:cell_offsets]) |> Map.merge(%{depth: depth, freeblocks: freeblocks})

      result = %{
        result
        | pages: [clean | result.pages],
          freeblock_count: result.freeblock_count + length(freeblocks)
      }

      next = Enum.map(children, &{&1, depth + 1}) ++ rest

      if length(next) > @max_pages,
        do: warn(result, :sqlite_schema_page_limit),
        else: walk(file, header, next, result)
    else
      {:error, issue, partial} -> warn(partial, issue)
      {:error, issue} -> warn(state, issue)
      false -> warn(state, :sqlite_overlapping_schema_cells)
    end
  end

  defp freeblock_budget(state, blocks) do
    if state.freeblock_count + length(blocks) <= @max_freeblocks,
      do: :ok,
      else: {:error, :sqlite_schema_freeblock_limit}
  end

  defp page_allowed?(number, depth, state) do
    cond do
      depth > @max_depth -> {:error, :sqlite_schema_depth_limit}
      MapSet.size(state.visited) >= @max_pages -> {:error, :sqlite_schema_page_limit}
      used?(state, number) -> {:error, :sqlite_schema_page_reused}
      true -> :ok
    end
  end

  defp kind_allowed?(%{type: :table_interior}, _, _), do: :ok

  defp kind_allowed?(%{type: :table_leaf}, depth, state)
       when is_nil(state.leaf_depth) or state.leaf_depth == depth, do: :ok

  defp kind_allowed?(%{type: :table_leaf}, _, _), do: {:error, :sqlite_schema_leaf_depth_mismatch}
  defp kind_allowed?(_, _, _), do: {:error, :sqlite_invalid_schema_btree_type}

  defp cells(file, header, page, bytes, state) do
    state = %{state | visited: MapSet.put(state.visited, page.page)}

    if page.interior do
      interior_cells(page, bytes, state)
    else
      leaf_cells(file, header, page, bytes, state)
    end
  end

  defp interior_cells(page, bytes, state) do
    result =
      Enum.reduce_while(page.cell_offsets, {:ok, [], []}, fn offset, {:ok, children, spans} ->
        case interior_cell(bytes, offset) do
          {:ok, child, finish} -> {:cont, {:ok, [child | children], [{offset, finish} | spans]}}
          error -> {:halt, error}
        end
      end)

    case result do
      {:ok, children, spans} -> {:ok, state, Enum.reverse(children) ++ [page.right_child], spans}
      {:error, issue} -> {:error, issue, state}
    end
  end

  defp interior_cell(bytes, offset) when offset + 4 < byte_size(bytes) do
    <<child::32>> = binary_part(bytes, offset, 4)
    with {:ok, _, finish} <- SQLiteRecord.read_varint(bytes, offset + 4), do: {:ok, child, finish}
  end

  defp interior_cell(_, _), do: {:error, :sqlite_truncated_interior_cell}

  defp leaf_cells(file, header, page, bytes, state) do
    state = %{state | leaf_depth: state.leaf_depth || page.depth}

    result =
      Enum.reduce_while(page.cell_offsets, {:ok, state, []}, fn offset, {:ok, acc, spans} ->
        case leaf_cell(file, header, bytes, offset, acc) do
          {:ok, next, finish} -> {:cont, {:ok, next, [{offset, finish} | spans]}}
          error -> {:halt, error}
        end
      end)

    case result do
      {:ok, acc, spans} -> {:ok, acc, [], spans}
      error -> error
    end
  end

  defp leaf_cell(_, _, _, _, %{records: count} = state) when count >= @max_records,
    do: {:error, :sqlite_schema_record_limit, state}

  defp leaf_cell(file, header, bytes, offset, state) do
    with {:ok, size, cursor} <- SQLiteRecord.read_varint(bytes, offset),
         true <- size <= @max_payload and size <= state.bytes_left,
         {:ok, rowid, cursor} <- SQLiteRecord.read_varint(bytes, cursor),
         :ok <- rowid_order(signed_rowid(rowid), state.last_rowid),
         {:ok, payload, finish, state} <- payload(file, header, bytes, cursor, size, state),
         {:ok, row} <- SQLiteRecord.decode_schema(payload, header.encoding) do
      row = Map.put(row, :rowid, signed_rowid(rowid))

      {:ok,
       %{
         state
         | rows: [row | state.rows],
           last_rowid: row.rowid,
           records: state.records + 1,
           bytes_left: state.bytes_left - size
       }, finish}
    else
      false -> {:error, :sqlite_schema_payload_limit, state}
      {:error, issue} -> {:error, issue, state}
      {:error, issue, partial} -> {:error, issue, partial}
    end
  end

  defp rowid_order(rowid, last) when is_nil(last) or rowid > last, do: :ok
  defp rowid_order(_, _), do: {:error, :sqlite_schema_rowid_order}

  defp signed_rowid(rowid) when rowid >= 0x8000000000000000, do: rowid - 0x10000000000000000
  defp signed_rowid(rowid), do: rowid

  defp payload(file, header, bytes, cursor, size, state) do
    local = local_bytes(size, header.usable_size)
    remaining = size - local
    finish = cursor + local + if(remaining > 0, do: 4, else: 0)

    if finish <= byte_size(bytes) do
      prefix = binary_part(bytes, cursor, local)

      if remaining == 0 do
        {:ok, prefix, finish, state}
      else
        <<next::32>> = binary_part(bytes, cursor + local, 4)
        overflow(file, header, next, remaining, [prefix], finish, state)
      end
    else
      {:error, :sqlite_truncated_schema_payload, state}
    end
  end

  defp local_bytes(size, usable) when size <= usable - 35, do: size

  defp local_bytes(size, usable) do
    min_local = div((usable - 12) * 32, 255) - 23
    candidate = min_local + rem(size - min_local, usable - 4)
    if candidate <= usable - 35, do: candidate, else: min_local
  end

  defp overflow(_, _, 0, 0, acc, finish, state),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), finish, state}

  defp overflow(_, _, _, 0, _, _, state), do: {:error, :sqlite_excess_overflow_chain, state}
  defp overflow(_, _, 0, _, _, _, state), do: {:error, :sqlite_truncated_overflow_chain, state}

  defp overflow(file, header, number, remaining, acc, finish, state) do
    with true <-
           MapSet.size(state.overflow) < @max_overflow and number > 1 and not used?(state, number),
         <<next::32, tail::binary>> <- SQLiteHeader.page(file, header, number) do
      size = min(remaining, byte_size(tail))
      chunk = binary_part(tail, 0, size)
      state = %{state | overflow: MapSet.put(state.overflow, number)}
      overflow(file, header, next, remaining - size, [chunk | acc], finish, state)
    else
      _ -> {:error, :sqlite_invalid_overflow_or_limit, state}
    end
  end

  defp used?(state, number),
    do:
      MapSet.member?(state.visited, number) or MapSet.member?(state.overflow, number) or
        MapSet.member?(state.free_pages, number)

  defp disjoint?(spans, freeblocks) do
    spans = Enum.sort(spans ++ Enum.map(freeblocks, &{&1.offset, &1.offset + &1.length}))

    spans
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [{_, finish}, {start, _}] -> finish <= start end)
  end

  defp warn(state, reason), do: %{state | warnings: [reason | state.warnings]}
end
