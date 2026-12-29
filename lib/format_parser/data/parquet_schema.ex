defmodule FormatParser.Data.ParquetSchema do
  @moduledoc "Bounded pre-order Parquet schema inventory with leaf paths and levels."
  alias FormatParser.Data.ParquetFields, as: F
  @max_nodes 4096
  @max_depth 32
  @max_path 4096

  @doc "Parses flattened schema elements into ordered nodes and leaf descriptors."
  @spec parse(term()) :: {:ok, map()} | {:error, atom()}
  def parse(raw) when is_list(raw) and length(raw) <= @max_nodes do
    with {:ok, root, tail} <- node(raw, [], 0, 0, 0),
         true <- is_nil(root.physical_type),
         {:ok, nodes, []} <- descendants(tail, root.child_count, [], 1, 0, 0, [root]) do
      nodes = Enum.reverse(nodes)
      leaves = Enum.filter(nodes, &(not is_nil(&1.physical_type)))
      paths = Enum.map(leaves, & &1.path)

      if MapSet.size(MapSet.new(paths)) == length(paths),
        do: {:ok, %{root_name: root.name, nodes: nodes, leaf_columns: leaves}},
        else: {:error, :duplicate_schema_path}
    else
      _ -> {:error, :invalid_parquet_schema}
    end
  end

  def parse(_), do: {:error, :parquet_schema_limit_or_invalid}

  defp node([field | tail], parent, depth, definition, repetition)
       when is_map(field) and depth <= @max_depth do
    name = F.text(field[4])
    kind = F.enum(:physical, field[1])
    repeat = F.enum(:repetition, field[3])
    children = if is_nil(field[5]) and not is_nil(kind), do: 0, else: F.count(field[5])
    path = if depth == 0, do: [], else: parent ++ [name]

    with true <- is_binary(name) and name != "" and valid_path?(path),
         true <- valid_shape?(kind, repeat, children, depth) do
      {definition, repetition} = levels(depth, repeat, definition, repetition)

      {:ok,
       %{
         name: name,
         path: path,
         depth: depth,
         physical_type: kind,
         repetition: repeat,
         child_count: children,
         type_length: F.count(field[2]),
         converted_type: F.enum(:converted, field[6]),
         scale: F.integer(field[7]),
         precision: F.count(field[8]),
         field_id: F.integer(field[9]),
         logical_type: F.logical(field[10]),
         max_definition_level: definition,
         max_repetition_level: repetition
       }, tail}
    else
      _ -> {:error, :invalid_schema_node}
    end
  end

  defp node(_, _, _, _, _), do: {:error, :invalid_schema_node}

  defp valid_path?(path),
    do: Enum.all?(path, &is_binary/1) and Enum.sum(Enum.map(path, &byte_size/1)) <= @max_path

  defp valid_shape?(nil, _, children, 0), do: is_integer(children)

  defp valid_shape?(kind, repeat, children, _)
       when repeat in [:required, :optional, :repeated] and is_integer(children) do
    (is_nil(kind) and children > 0) or (not is_nil(kind) and children == 0)
  end

  defp valid_shape?(_, _, _, _), do: false

  defp levels(0, _, definition, repetition), do: {definition, repetition}
  defp levels(_, :required, definition, repetition), do: {definition, repetition}
  defp levels(_, :optional, definition, repetition), do: {definition + 1, repetition}
  defp levels(_, :repeated, definition, repetition), do: {definition + 1, repetition + 1}

  defp descendants(tail, 0, _, _, _, _, nodes), do: {:ok, nodes, tail}

  defp descendants(tail, count, parent, depth, definition, repetition, nodes) do
    with {:ok, item, rest} <- node(tail, parent, depth, definition, repetition),
         {:ok, nodes, rest} <-
           descendants(
             rest,
             item.child_count,
             item.path,
             depth + 1,
             item.max_definition_level,
             item.max_repetition_level,
             [item | nodes]
           ) do
      descendants(rest, count - 1, parent, depth, definition, repetition, nodes)
    end
  end
end
