defmodule FormatParser.Data.SQLite do
  @moduledoc "SQLite3 database header, freelist and schema-only metadata inventory."
  alias FormatParser.Data
  alias FormatParser.Data.{SQLiteFreelist, SQLiteHeader, SQLitePage, SQLiteSchema}

  @doc "Reads SQLite metadata without executing SQL, opening a database or replaying WAL/journals."
  @spec parse(binary()) :: Data.t()
  def parse(file) do
    base = %{
      file_size: byte_size(file),
      complete: false,
      application_records_read: false,
      sql_executed: false,
      wal_replayed: false
    }

    metadata =
      case SQLiteHeader.parse(file) do
        {:ok, header} -> inventory(file, header)
        {:error, issue} -> %{warnings: [issue]}
      end

    %Data{format: :sqlite3, intrinsics: Map.merge(base, metadata)}
  end

  defp inventory(file, header) do
    free = SQLiteFreelist.parse(file, header)
    schema = SQLiteSchema.parse(file, header, free.free_pages)
    {objects, root_warnings} = roots(file, header, schema, free.free_pages)
    warnings = header.warnings ++ free.warnings ++ schema.warnings ++ root_warnings

    %{
      header: header,
      pointer_maps: SQLiteHeader.pointer_maps(header),
      freelist: Map.drop(free, [:free_pages]),
      schema: Map.drop(schema, [:visited_pages, :objects]) |> Map.put(:objects, objects),
      statistics: stats(header, free, schema, objects),
      complete: warnings == [],
      warnings: warnings
    }
  end

  defp roots(file, header, schema, free) do
    occupied = MapSet.union(schema.visited_pages, free)

    {objects, _, warnings} =
      Enum.reduce(schema.objects, {[], occupied, []}, fn object, {acc, used, warnings} ->
        case root(file, header, object, used) do
          {:ok, descriptor, used} ->
            {[Map.put(object, :root_btree, descriptor) | acc], used, warnings}

          {:error, issue} ->
            {[Map.put(object, :root_btree, nil) | acc], used, [issue | warnings]}
        end
      end)

    {Enum.reverse(objects), Enum.reverse(Enum.uniq(warnings))}
  end

  defp root(_, _, %{root_page: page}, used) when page in [0, nil], do: {:ok, nil, used}

  defp root(file, header, %{root_page: page, type: kind}, used) do
    with true <- not MapSet.member?(used, page),
         {:ok, root, _} <- SQLitePage.header_only(file, header, page),
         true <- valid_root?(kind, root.type) do
      descriptor =
        Map.take(root, [
          :page,
          :type,
          :cell_count,
          :interior,
          :fragmented_free_bytes,
          :first_freeblock
        ])

      {:ok, descriptor, MapSet.put(used, page)}
    else
      _ -> {:error, :sqlite_invalid_or_reused_object_root}
    end
  end

  defp valid_root?(:table, kind),
    do: kind in [:table_interior, :table_leaf, :index_interior, :index_leaf]

  defp valid_root?(:index, kind), do: kind in [:index_interior, :index_leaf]
  defp valid_root?(_, _), do: false

  defp stats(header, free, schema, objects) do
    roots = Enum.map(objects, & &1.root_btree) |> Enum.filter(&is_map/1)

    %{
      physical_pages: header.physical_page_count,
      accessible_pages: header.accessible_page_count,
      schema_pages: schema.schema_page_count,
      schema_overflow_pages: schema.overflow_page_count,
      schema_objects: length(objects),
      objects_by_type: Enum.frequencies_by(objects, & &1.type),
      internal_objects: Enum.count(objects, & &1.internal),
      root_pages: length(roots),
      root_pages_by_type: Enum.frequencies_by(roots, & &1.type),
      freelist_pages: free.page_count,
      freelist_trunk_pages: length(free.trunks),
      known_pointer_map_pages: SQLiteHeader.pointer_maps(header).page_count
    }
  end
end
