defmodule FormatParser.Data.DuckDB do
  @moduledoc "Version-aware DuckDB checkpoint metadata; no query engine, native binding or WAL replay."
  import Bitwise
  alias FormatParser.Data
  alias FormatParser.Data.{DuckDBCatalog, DuckDBChain, DuckDBFreelist, DuckDBHeader}
  @invalid 0xFFFFFFFFFFFFFFFF

  @doc "Inventory the main and checkpoint headers, free-list and supported catalog metadata."
  @spec parse(binary()) :: Data.t()
  def parse(bytes) do
    base = %{
      file_size: byte_size(bytes),
      complete: false,
      wal_replayed: false,
      sql_executed: false,
      table_records_read: false
    }

    metadata =
      case DuckDBHeader.parse(bytes) do
        {:ok, header} -> inventory(bytes, header)
        {:error, issue} -> %{warnings: [issue]}
      end

    %Data{format: :duckdb, intrinsics: Map.merge(base, metadata)}
  end

  defp inventory(_, %{selected_header: nil} = header),
    do: %{header: header, warnings: header.warnings, catalog: nil, freelist: nil}

  defp inventory(bytes, header) do
    {free, allocation} = DuckDBFreelist.parse(bytes, header)
    {catalog, chain} = catalog(bytes, header, allocation, free)
    tail = tail_blocks(header, free)

    header_warnings =
      if tail.complete,
        do: Enum.reject(header.warnings, &(&1 == :duckdb_declared_blocks_absent)),
        else: header.warnings

    warnings = header_warnings ++ free.warnings ++ catalog.warnings ++ tail.warnings

    %{
      header: header,
      freelist: free,
      catalog: catalog,
      catalog_chain: chain,
      truncated_free_tail: tail,
      complete: warnings == [] and catalog.complete and free.complete,
      warnings: Enum.uniq(warnings)
    }
  end

  defp catalog(_, %{metadata_block: @invalid}, _, _),
    do: {%{entries: [], declared_count: 0, complete: true, warnings: [], consumed_bytes: 0}, nil}

  defp catalog(_, _, nil, _),
    do: {%{entries: [], complete: false, warnings: [:duckdb_catalog_allocation_unavailable]}, nil}

  defp catalog(bytes, header, allocation, _) do
    case DuckDBChain.read(bytes, header, header.metadata_block, allocation) do
      {:ok, payload, chain} ->
        {validate_table_pointers(
           read_catalog(payload, header),
           header,
           allocation,
           chain.subblock_size
         ), chain}

      {:error, issue, chain} ->
        {%{entries: [], complete: false, warnings: [issue]}, chain}
    end
  end

  defp read_catalog(bytes, %{storage_version: 64, serialization_compatibility: 1}),
    do: DuckDBCatalog.parse(bytes)

  defp read_catalog(bytes, %{storage_version: 67, serialization_compatibility: 6}),
    do: DuckDBCatalog.parse(bytes)

  defp read_catalog(_, _),
    do: %{entries: [], complete: false, warnings: [:duckdb_unsupported_catalog_serialization]}

  defp validate_table_pointers(catalog, header, allocation, size) do
    entries = Enum.map(catalog.entries, &table_pointer(&1, header, allocation, size))
    invalid = Enum.any?(entries, &(Map.get(&1, :metadata_pointer_valid) == false))

    warnings =
      if invalid,
        do: [:duckdb_invalid_table_metadata_pointer | catalog.warnings],
        else: catalog.warnings

    %{catalog | entries: entries, warnings: warnings, complete: catalog.complete and not invalid}
  end

  defp table_pointer(
         %{metadata_pointer: %{packed_block: raw, offset: offset}} = entry,
         header,
         allocation,
         size
       ) do
    ptr = DuckDBChain.pointer(raw)

    valid =
      is_map(ptr) and ptr.block_id < header.block_count and
        ptr.block_id < header.physical_block_count and ptr.slot < 64 and offset >= 8 and
        offset <= size and allocated?(ptr, allocation)

    Map.put(entry, :metadata_pointer_valid, valid)
  end

  defp table_pointer(entry, _, _, _), do: entry

  defp allocated?(ptr, allocation) do
    case Map.fetch(allocation, ptr.block_id) do
      {:ok, bitmap} -> (bitmap &&& 1 <<< ptr.slot) == 0
      :error -> false
    end
  end

  defp tail_blocks(header, free) do
    missing = max(header.block_count - header.physical_block_count, 0)

    absent_free =
      Enum.count(Map.get(free, :free_blocks, []), &(&1 >= header.physical_block_count))

    complete = missing == absent_free and free.complete

    %{
      declared_not_physical: missing,
      accounted_for_by_free_blocks: absent_free,
      complete: complete,
      warnings:
        if(missing > 0 and not complete, do: [:duckdb_unexplained_missing_blocks], else: [])
    }
  end
end
