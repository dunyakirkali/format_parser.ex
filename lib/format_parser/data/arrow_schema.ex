defmodule FormatParser.Data.ArrowSchema do
  @moduledoc "Bounded Arrow IPC schema, logical type and dictionary descriptors."
  alias FormatParser.Data.ArrowType, as: Type
  alias FormatParser.Data.FlatBuffer, as: FB
  @max_fields 4096
  @max_depth 32
  @max_kv 4096
  @simple_buffer_types [
    :int,
    :floating_point,
    :bool,
    :decimal,
    :date,
    :time,
    :timestamp,
    :interval,
    :fixed_size_binary,
    :duration
  ]
  @one_child [:list, :large_list, :fixed_size_list, :list_view, :large_list_view, :map]

  @doc "Decodes an Arrow Schema table without reading application record data."
  @spec parse(map()) :: {:ok, map()} | {:error, atom()}
  def parse(table) do
    with {:ok, endian} <- FB.scalar(table, 0, :i16, 0),
         {:ok, vector} <- FB.vector(table, 1, 4),
         {:ok, fields, budget} <- fields(vector, 0, %{fields: @max_fields, kv: @max_kv}),
         {:ok, metadata} <- key_values(table, 2, budget.kv),
         {:ok, feature_vector} <- FB.vector(table, 3, 8),
         {:ok, features} <- Type.scalars(feature_vector, :i64) do
      layout = layouts(fields)
      dictionaries = dictionaries(fields)

      {:ok,
       %{
         endianness: Type.enum(endian, %{0 => :little, 1 => :big}),
         fields: fields,
         field_count: length(fields),
         total_fields: @max_fields - budget.fields,
         custom_metadata: metadata,
         features:
           Enum.map(
             features || [],
             &Type.enum(&1, %{0 => :unused, 1 => :dictionary_replacement, 2 => :compressed_body})
           ),
         dictionaries: dictionaries,
         dictionary_ids: dictionaries |> Enum.map(& &1.id) |> Enum.uniq(),
         expected_field_nodes: layout.nodes,
         expected_buffers: layout.buffers,
         variadic_field_count: layout.variadic
       }}
    end
  end

  @doc "Reports custom metadata key names and value lengths only; metadata values are not exposed."
  @spec key_values(map(), non_neg_integer()) :: {:ok, list()} | {:error, atom()}
  def key_values(table, field_index), do: key_values(table, field_index, @max_kv)

  defp key_values(table, field_index, budget) do
    with {:ok, vector} <- FB.vector(table, field_index, 4) do
      read_key_values(vector, budget)
    end
  end

  @doc "Alias for `key_values/2`."
  @spec custom_metadata(map(), non_neg_integer()) :: {:ok, list()} | {:error, atom()}
  def custom_metadata(table, field_index), do: key_values(table, field_index)

  defp read_key_values(nil, _), do: {:ok, []}

  defp read_key_values(%{count: count} = vector, budget) when count <= budget,
    do: read_key_values(vector, 0, [])

  defp read_key_values(_, _), do: {:error, :arrow_schema_metadata_limit}

  defp read_key_values(%{count: count}, count, acc), do: {:ok, Enum.reverse(acc)}

  defp read_key_values(vector, i, acc) do
    with {:ok, table} <- FB.element_table(vector, i),
         {:ok, key_size} <- FB.string_length(table, 0),
         {:ok, value_size} <- FB.string_length(table, 1) do
      metadata = %{
        key: key_name(table, key_size),
        key_bytes: key_size,
        value_bytes: value_size,
        value_present: is_integer(value_size)
      }

      read_key_values(vector, i + 1, [metadata | acc])
    else
      {:error, _} = error -> error
    end
  end

  defp key_name(table, size) when is_integer(size) and size <= 4096 do
    case FB.string(table, 0) do
      {:ok, name} -> name
      _ -> nil
    end
  end

  defp key_name(_, _), do: nil

  defp fields(nil, _, budget), do: {:ok, [], budget}
  defp fields(%{count: 0}, _, budget), do: {:ok, [], budget}

  defp fields(%{count: count} = vector, depth, budget)
       when count <= budget.fields and depth < @max_depth do
    fields(vector, depth, budget, 0, [])
  end

  defp fields(_, _, _), do: {:error, :arrow_schema_field_limit}

  defp fields(%{count: count}, _, budget, count, acc), do: {:ok, Enum.reverse(acc), budget}

  defp fields(vector, depth, %{fields: fields_left} = budget, i, acc) when fields_left > 0 do
    with {:ok, table} <- FB.element_table(vector, i),
         {:ok, item, budget} <- field(table, depth, %{budget | fields: fields_left - 1}) do
      fields(vector, depth, budget, i + 1, [item | acc])
    else
      {:error, _} = error -> error
    end
  end

  defp fields(_, _, _, _, _), do: {:error, :arrow_schema_field_limit}

  defp field(table, depth, budget) do
    with {:ok, name} <- Type.read_text(table, 0),
         {:ok, nullable} <- FB.scalar(table, 1, :bool, false),
         {:ok, type_id} <- FB.scalar(table, 2, :u8, 0),
         {:ok, type_table} <- FB.table(table, 3),
         {:ok, type} <- Type.parse(type_id, type_table),
         {:ok, dictionary_table} <- FB.table(table, 4),
         {:ok, dictionary} <- dictionary(dictionary_table),
         {:ok, metadata} <- key_values(table, 6, budget.kv),
         {:ok, child_vector} <- FB.vector(table, 5, 4),
         {:ok, children, budget} <-
           fields(child_vector, depth + 1, %{budget | kv: budget.kv - length(metadata)}),
         :ok <- validate_children(type, children) do
      {:ok,
       %{
         name: name,
         nullable: nullable,
         type: type,
         dictionary: dictionary,
         children: children,
         custom_metadata: metadata
       }, budget}
    end
  end

  defp dictionary(nil), do: {:ok, nil}

  defp dictionary(table) do
    with {:ok, id} <- FB.scalar(table, 0, :i64, 0),
         {:ok, index_table} <- FB.table(table, 1),
         {:ok, index_type} <- dictionary_index(index_table),
         {:ok, ordered} <- FB.scalar(table, 2, :bool, false),
         {:ok, kind} <- FB.scalar(table, 3, :i16, 0) do
      {:ok,
       %{
         id: id,
         index_type: index_type,
         ordered: ordered,
         kind: Type.enum(kind, %{0 => :dense_array})
       }}
    end
  end

  defp dictionary_index(nil), do: {:ok, %{bit_width: 32, signed: true}}
  defp dictionary_index(table), do: Type.integer(table)

  defp validate_children(%{name: :unknown}, _), do: :ok
  defp validate_children(%{name: :struct}, _), do: :ok

  defp validate_children(%{name: :union, type_ids: ids}, children),
    do: validate_union(ids, children)

  defp validate_children(%{name: :map}, children), do: validate_map(children)
  defp validate_children(%{name: :run_end_encoded}, children), do: validate_runs(children)
  defp validate_children(%{name: name}, [_]) when name in @one_child, do: :ok

  defp validate_children(%{name: name}, _) when name in @one_child,
    do: {:error, :arrow_invalid_child_count}

  defp validate_children(_, []), do: :ok
  defp validate_children(_, _), do: {:error, :arrow_invalid_child_count}

  defp validate_union(nil, children) when length(children) <= 128, do: :ok

  defp validate_union(ids, children) when is_list(ids) do
    if length(ids) == length(children) and Enum.all?(ids, &(&1 in 0..127)) and
         length(Enum.uniq(ids)) == length(ids),
       do: :ok,
       else: {:error, :arrow_invalid_union_type_ids}
  end

  defp validate_union(_, _), do: {:error, :arrow_invalid_union_type_ids}

  defp validate_map([
         %{nullable: false, type: %{name: :struct}, children: [%{nullable: false}, _]}
       ]),
       do: :ok

  defp validate_map(_), do: {:error, :arrow_invalid_map_children}

  defp validate_runs([
         %{nullable: false, dictionary: nil, type: %{name: :int, signed: true, bit_width: width}},
         _
       ])
       when width in [16, 32, 64], do: :ok

  defp validate_runs(_), do: {:error, :arrow_invalid_run_end_children}

  defp dictionaries(fields) do
    Enum.flat_map(fields, &field_dictionaries/1)
  end

  defp field_dictionaries(%{dictionary: nil, children: children}), do: dictionaries(children)

  defp field_dictionaries(%{dictionary: dictionary, children: children} = field) do
    value_layout = field_layout(%{field | dictionary: nil})

    [
      Map.merge(dictionary, %{
        field_name: field.name,
        value_type: field.type,
        value_layout: value_layout
      })
      | dictionaries(children)
    ]
  end

  defp layouts(fields),
    do:
      Enum.reduce(fields, %{nodes: 0, buffers: 0, variadic: 0}, fn field, acc ->
        merge(acc, field_layout(field))
      end)

  defp field_layout(%{dictionary: dictionary}) when is_map(dictionary),
    do: %{nodes: 1, buffers: 2, variadic: 0}

  defp field_layout(%{type: type, children: children}) do
    merge(type_layout(type), layouts(children))
  end

  defp type_layout(%{name: :unknown}), do: %{nodes: nil, buffers: nil, variadic: nil}

  defp type_layout(%{name: name}) when name in [:null, :run_end_encoded],
    do: %{nodes: 1, buffers: 0, variadic: 0}

  defp type_layout(%{name: name}) when name in [:struct, :fixed_size_list],
    do: %{nodes: 1, buffers: 1, variadic: 0}

  defp type_layout(%{name: name})
       when name in @simple_buffer_types or name in [:list, :large_list, :map],
       do: %{nodes: 1, buffers: 2, variadic: 0}

  defp type_layout(%{name: name})
       when name in [:binary, :utf8, :large_binary, :large_utf8, :list_view, :large_list_view],
       do: %{nodes: 1, buffers: 3, variadic: 0}

  defp type_layout(%{name: name}) when name in [:binary_view, :utf8_view],
    do: %{nodes: 1, buffers: 2, variadic: 1}

  defp type_layout(%{name: :union, mode: :sparse}), do: %{nodes: 1, buffers: 1, variadic: 0}
  defp type_layout(%{name: :union, mode: :dense}), do: %{nodes: 1, buffers: 2, variadic: 0}
  defp type_layout(_), do: %{nodes: nil, buffers: nil, variadic: nil}

  defp merge(left, right) do
    %{
      nodes: sum(left.nodes, right.nodes),
      buffers: sum(left.buffers, right.buffers),
      variadic: sum(left.variadic, right.variadic)
    }
  end

  defp sum(a, b) when is_integer(a) and is_integer(b), do: a + b
  defp sum(_, _), do: nil
end
