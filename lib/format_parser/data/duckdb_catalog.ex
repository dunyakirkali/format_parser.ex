defmodule FormatParser.Data.DuckDBCatalog do
  @moduledoc "Bounded decoder for the field-ID checkpoint catalog format in DuckDB v1.1.0."
  alias FormatParser.Data.DuckDBCatalogType, as: T
  alias FormatParser.Data.DuckDBCatalogWire, as: W
  @max_input 8 * 1024 * 1024
  @kinds %{
    1 => :table,
    2 => :schema,
    3 => :view,
    4 => :index,
    6 => :sequence,
    8 => :type,
    30 => :macro,
    31 => :table_macro
  }

  @doc "Inventories known catalog descriptors without reading row data or executing expressions."
  @spec parse(binary()) :: map()
  def parse(bytes) when is_binary(bytes) and byte_size(bytes) <= @max_input do
    {count, rest} = W.required(bytes, 100, &W.uint/1)
    if count > 4096, do: W.fail(:catalog_entry_limit, rest)
    walk(rest, count, count, [], 4096, byte_size(bytes))
  catch
    {:duckdb_catalog, issue, rest} ->
      result([], nil, false, [issue], byte_size(bytes) - byte_size(rest))
  end

  def parse(_), do: result([], nil, false, [:catalog_input_limit], 0)

  defp walk(rest, 0, declared, acc, _, size) do
    tail = W.finish(rest)
    result(acc, declared, true, [], size - byte_size(tail))
  catch
    {:duckdb_catalog, issue, tail} ->
      result(acc, declared, false, [issue], size - byte_size(tail))
  end

  defp walk(rest, left, declared, acc, column_budget, size) do
    case entry(rest) do
      {:ok, item, tail} ->
        used = length(Map.get(item, :columns, []))

        if used > column_budget do
          result(acc, declared, false, [:catalog_column_limit], size - byte_size(rest))
        else
          walk(tail, left - 1, declared, [item | acc], column_budget - used, size)
        end

      {:partial, item, issue, tail} ->
        acc = if item, do: [Map.put(item, :complete, false) | acc], else: acc
        result(acc, declared, false, [issue], size - byte_size(tail))
    end
  end

  defp result(acc, count, complete, warnings, consumed) do
    %{
      entries: Enum.reverse(acc),
      declared_count: count,
      complete: complete,
      warnings: warnings,
      consumed_bytes: consumed
    }
  end

  defp entry(bytes) do
    {id, rest} = W.required(bytes, 99, &W.uint/1)
    kind = Map.get(@kinds, id) || W.fail(:unsupported_catalog_entry_type, rest)
    {present, rest} = W.required(rest, 100, &W.boolean/1)
    if not present, do: W.fail(:null_catalog_entry, rest)
    {base, rest} = base(rest, id, kind)
    entry_details(base, rest)
  catch
    {:duckdb_catalog, issue, rest} -> {:partial, nil, issue, rest}
  end

  defp base(bytes, id, kind) do
    {inner_id, rest} = W.required(bytes, 100, &W.uint/1)
    if inner_id != id, do: W.fail(:catalog_entry_type_mismatch, rest)
    {catalog, rest} = W.optional(rest, 101, &W.name/1, nil)
    {schema, rest} = W.optional(rest, 102, &W.name/1, nil)
    {temporary, rest} = W.optional(rest, 103, &W.boolean/1, false)
    {internal, rest} = W.optional(rest, 104, &W.boolean/1, false)
    {conflict, rest} = W.required(rest, 105, &W.uint/1)
    {sql_bytes, rest} = W.optional(rest, 106, &W.size/1, nil)
    {comment_bytes, rest} = W.optional(rest, 107, &comment/1, nil)
    {tags, rest} = W.optional(rest, 108, &W.tags/1, 0)

    {%{
       type: kind,
       catalog: catalog,
       schema: schema,
       temporary: temporary,
       internal: internal,
       conflict_mode: conflict,
       sql_bytes: sql_bytes,
       comment_bytes: comment_bytes,
       tag_count: tags
     }, rest}
  end

  defp entry_details(%{type: :schema} = base, rest),
    do: finish_entry(Map.put(base, :name, base.schema), rest)

  defp entry_details(base, rest) do
    {name, rest} = W.optional(rest, 200, &W.name/1, nil)
    base = Map.put(base, :name, name)

    try do
      {details, rest} = details(base.type, rest)
      finish_detail(Map.merge(base, details), rest)
    catch
      {:duckdb_catalog, issue, rest} -> {:partial, base, issue, rest}
    end
  end

  defp finish_detail(base, rest) do
    outer_details(base, W.finish(rest))
  catch
    {:duckdb_catalog, issue, rest} -> {:partial, base, issue, rest}
  end

  defp finish_entry(base, rest) do
    {:ok, Map.put(base, :complete, true), rest |> W.finish() |> W.finish()}
  catch
    {:duckdb_catalog, issue, rest} -> {:partial, base, issue, rest}
  end

  defp details(:table, rest) do
    {columns, rest} = W.required(rest, 201, &columns/1)

    {constraints, rest} =
      W.optional(
        rest,
        202,
        fn list -> W.list(list, fn data -> W.nullable(data, &constraint/1) end) end,
        []
      )

    {%{columns: columns, constraint_count: length(constraints), constraints: constraints}, rest}
  end

  defp details(:sequence, rest) do
    {usage, rest} = W.optional(rest, 201, &W.uint/1, 0)
    {_, rest} = W.optional(rest, 202, &W.sint/1, nil)
    {_, rest} = W.optional(rest, 203, &W.sint/1, nil)
    {_, rest} = W.optional(rest, 204, &W.sint/1, nil)
    {_, rest} = W.optional(rest, 205, &W.sint/1, nil)
    {cycle, rest} = W.optional(rest, 206, &W.boolean/1, false)
    {%{usage_count: usage, cycle: cycle}, rest}
  end

  defp details(:type, rest) do
    {type, rest} = W.required(rest, 201, &T.parse/1)
    {%{logical_type: type}, rest}
  end

  defp details(:view, rest) do
    {aliases, rest} = W.optional(rest, 201, fn data -> W.list(data, &W.name/1) end, [])
    {types, rest} = W.optional(rest, 202, fn data -> W.list(data, &T.parse/1) end, [])
    {%{aliases: aliases, column_types: types}, rest}
  end

  defp details(:index, rest) do
    {table, rest} = W.optional(rest, 201, &W.name/1, nil)
    {_, rest} = W.optional(rest, 202, &W.uint/1, nil)
    {kind, rest} = W.required(rest, 203, &W.uint/1)
    {%{table: table, constraint_type: kind}, rest}
  end

  defp details(_, rest), do: W.fail(:unsupported_catalog_expression, rest)

  defp columns(bytes) do
    {columns, rest} = W.optional(bytes, 100, fn data -> W.list(data, &column/1) end, [])
    {columns, W.finish(rest)}
  end

  defp column(bytes) do
    {name, rest} = W.optional(bytes, 100, &W.name/1, nil)
    {type, rest} = W.required(rest, 101, &T.parse/1)
    {category, rest} = W.required(rest, 103, &W.uint/1)
    {compression, rest} = W.required(rest, 104, &W.uint/1)
    {comment_bytes, rest} = W.optional(rest, 105, &comment/1, nil)
    {tags, rest} = W.optional(rest, 106, &W.tags/1, 0)

    {%{
       name: name,
       logical_type: type,
       category: category,
       compression: compression,
       comment_bytes: comment_bytes,
       tag_count: tags
     }, W.finish(rest)}
  end

  defp constraint(bytes) do
    {kind, rest} = W.required(bytes, 100, &W.uint/1)
    constraint_details(kind, rest)
  end

  defp constraint_details(1, bytes) do
    {index, rest} = W.required(bytes, 200, &W.uint/1)
    {%{type: :not_null, index: index}, W.finish(rest)}
  end

  defp constraint_details(3, bytes) do
    {pk, rest} = W.optional(bytes, 200, &W.boolean/1, false)
    {index, rest} = W.required(rest, 201, &W.uint/1)
    {columns, rest} = W.optional(rest, 202, fn data -> W.list(data, &W.name/1) end, [])
    {%{type: :unique, primary_key: pk, index: index, columns: columns}, W.finish(rest)}
  end

  defp constraint_details(_, bytes), do: W.fail(:unsupported_catalog_constraint, bytes)

  defp comment(bytes) do
    {type, rest} = W.required(bytes, 100, &T.parse/1)
    {null, rest} = W.required(rest, 101, &W.boolean/1)
    {size, rest} = comment_value(type, null, rest)
    {size, W.finish(rest)}
  end

  defp comment_value(_, true, rest), do: {nil, rest}
  defp comment_value(%{name: :varchar}, false, rest), do: W.required(rest, 102, &W.size/1)
  defp comment_value(_, false, rest), do: W.fail(:unsupported_catalog_comment_type, rest)

  defp outer_details(%{type: :table} = base, rest) do
    {pointer, rest} = W.required(rest, 101, &metadata_pointer/1)
    {rows, rest} = W.required(rest, 102, &W.uint/1)
    {pointers, rest} = W.required(rest, 103, fn data -> W.list(data, &block_pointer/1) end)
    {indexes, rest} = W.optional(rest, 104, fn data -> W.list(data, &index_storage/1) end, [])

    item =
      Map.merge(base, %{
        row_count: rows,
        metadata_pointer: pointer,
        index_pointer_count: length(pointers),
        index_storage_count: length(indexes),
        complete: true
      })

    {:ok, item, W.finish(rest)}
  catch
    {:duckdb_catalog, issue, rest} -> {:partial, base, issue, rest}
  end

  defp outer_details(base, rest), do: {:ok, Map.put(base, :complete, true), W.finish(rest)}

  defp metadata_pointer(bytes) do
    {block, rest} = W.optional(bytes, 100, &W.uint/1, 0)
    {offset, rest} = W.optional(rest, 101, &W.uint/1, 0)
    {%{packed_block: block, offset: offset}, W.finish(rest)}
  end

  defp block_pointer(bytes) do
    {block, rest} = W.required(bytes, 100, &W.sint/1)
    {offset, rest} = W.optional(rest, 101, &W.uint/1, 0)
    {%{block: block, offset: offset}, W.finish(rest)}
  end

  defp index_storage(bytes) do
    {name, rest} = W.optional(bytes, 100, &W.name/1, nil)
    {root, rest} = W.optional(rest, 101, &W.uint/1, 0)
    {allocators, rest} = W.optional(rest, 102, fn data -> W.list(data, &allocator/1) end, [])
    {%{name: name, root: root, allocator_count: length(allocators)}, W.finish(rest)}
  end

  defp allocator(bytes) do
    {_, rest} = W.optional(bytes, 100, &W.uint/1, nil)
    {_, rest} = W.optional(rest, 101, &numbers/1, [])
    {_, rest} = W.optional(rest, 102, fn data -> W.list(data, &block_pointer/1) end, [])
    {_, rest} = W.optional(rest, 103, &numbers/1, [])
    {_, rest} = W.optional(rest, 104, &numbers/1, [])
    {_, rest} = W.optional(rest, 105, &numbers/1, [])
    {nil, W.finish(rest)}
  end

  defp numbers(bytes) do
    W.list(bytes, &W.uint/1)
  end
end
