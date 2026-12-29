defmodule FormatParser.Data.SQLiteFreelist do
  @moduledoc "Bounded SQLite freelist trunk inventory, never reads freelist leaf content."
  alias FormatParser.Data.SQLiteHeader
  @max_pages 8192
  @max_trunks 1024

  @doc "Walks trunk page links and inventories free page numbers without reading free leaves."
  @spec parse(binary(), map()) :: map()
  def parse(file, header) do
    state = %{trunks: [], seen: MapSet.new(), warnings: [], complete: false}
    state = walk(file, header, header.first_freelist_trunk, state)
    observed = MapSet.size(state.seen)

    warnings =
      if state.complete and observed != header.freelist_page_count,
        do: [:sqlite_freelist_count_mismatch | state.warnings],
        else: state.warnings

    %{
      trunks: Enum.reverse(state.trunks),
      page_count: observed,
      declared_page_count: header.freelist_page_count,
      complete: state.complete and warnings == [],
      warnings: Enum.reverse(warnings),
      free_pages: state.seen,
      leaf_contents_read: false
    }
  end

  defp walk(_, _, 0, state), do: %{state | complete: true}

  defp walk(_, _, _, %{trunks: trunks} = state) when length(trunks) >= @max_trunks,
    do: warn(state, :sqlite_freelist_trunk_limit)

  defp walk(file, header, page, state) do
    with true <- page > 1 and not MapSet.member?(state.seen, page),
         <<next::32, count::32, tail::binary>> <- SQLiteHeader.page(file, header, page),
         true <-
           count <= div(header.usable_size, 4) - 2 and
             count <= @max_pages - MapSet.size(state.seen) - 1,
         leaves <- for(<<leaf::32 <- binary_part(tail, 0, count * 4)>>, do: leaf),
         {:ok, seen} <- add_pages([page | leaves], header, state.seen) do
      trunk = %{page: page, next: next, leaf_pages: leaves, leaf_count: count}
      walk(file, header, next, %{state | trunks: [trunk | state.trunks], seen: seen})
    else
      _ -> warn(state, :sqlite_invalid_freelist_or_limit)
    end
  end

  defp add_pages(pages, header, seen) do
    Enum.reduce_while(pages, {:ok, seen}, fn page, {:ok, acc} ->
      if page > 1 and SQLiteHeader.valid_page?(header, page) and not MapSet.member?(acc, page),
        do: {:cont, {:ok, MapSet.put(acc, page)}},
        else: {:halt, :error}
    end)
  end

  defp warn(state, issue), do: %{state | warnings: [issue | state.warnings]}
end
