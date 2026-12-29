defmodule FormatParser.Data.DuckDBCatalogType do
  @moduledoc false
  alias FormatParser.Data.DuckDBCatalogWire, as: W

  @types %{
    0 => :invalid,
    1 => :sqlnull,
    2 => :unknown,
    3 => :any,
    4 => :user,
    10 => :boolean,
    11 => :tinyint,
    12 => :smallint,
    13 => :integer,
    14 => :bigint,
    15 => :date,
    16 => :time,
    17 => :timestamp_sec,
    18 => :timestamp_ms,
    19 => :timestamp,
    20 => :timestamp_ns,
    21 => :decimal,
    22 => :float,
    23 => :double,
    24 => :char,
    25 => :varchar,
    26 => :blob,
    27 => :interval,
    28 => :utinyint,
    29 => :usmallint,
    30 => :uinteger,
    31 => :ubigint,
    32 => :timestamp_tz,
    34 => :time_tz,
    36 => :bit,
    37 => :string_literal,
    38 => :integer_literal,
    39 => :varint,
    49 => :uhugeint,
    50 => :hugeint,
    51 => :pointer,
    53 => :validity,
    54 => :uuid,
    100 => :struct,
    101 => :list,
    102 => :map,
    103 => :table,
    104 => :enum,
    105 => :aggregate_state,
    106 => :lambda,
    107 => :union,
    108 => :array
  }

  @doc false
  @spec parse(binary()) :: {map(), binary()}
  def parse(bytes), do: parse(bytes, 0)

  defp parse(bytes, depth) when depth < 24 do
    {id, rest} = W.required(bytes, 100, &W.uint/1)
    type = Map.get(@types, id) || W.fail(:unknown_catalog_logical_type, rest)

    {extra, rest} =
      W.optional(rest, 101, &W.nullable(&1, fn data -> extra(data, depth + 1) end), nil)

    {%{id: id, name: type, extra: extra}, W.finish(rest)}
  end

  defp parse(bytes, _), do: W.fail(:catalog_type_depth_limit, bytes)

  defp extra(bytes, depth) do
    {kind, rest} = W.required(bytes, 100, &W.uint/1)
    {alias_name, rest} = W.optional(rest, 101, &W.name/1, nil)
    {details, rest} = extra_details(kind, rest, depth)
    {Map.merge(%{kind: kind, alias: alias_name}, details), W.finish(rest)}
  end

  defp extra_details(kind, rest, _) when kind in [0, 1], do: {%{}, rest}

  defp extra_details(2, rest, _) do
    {width, rest} = W.optional(rest, 200, &W.uint/1, 0)
    {scale, rest} = W.optional(rest, 201, &W.uint/1, 0)
    {%{width: width, scale: scale}, rest}
  end

  defp extra_details(3, rest, _) do
    {collation, rest} = W.optional(rest, 200, &W.name/1, nil)
    {%{collation: collation}, rest}
  end

  defp extra_details(4, rest, depth) do
    {child, rest} = W.required(rest, 200, &parse(&1, depth))
    {%{child: child}, rest}
  end

  defp extra_details(5, rest, depth) do
    {children, rest} = W.optional(rest, 200, &W.list(&1, fn data -> child(data, depth) end), [])
    {%{children: children}, rest}
  end

  defp extra_details(6, rest, _) do
    {count, rest} = W.required(rest, 200, &W.uint/1)
    {sizes, rest} = W.required(rest, 201, fn data -> W.list(data, &W.size/1) end)
    if count != length(sizes), do: W.fail(:catalog_enum_count_mismatch, rest)
    {%{value_count: count}, rest}
  end

  defp extra_details(7, rest, _) do
    {name, rest} = W.optional(rest, 200, &W.name/1, nil)
    {catalog, rest} = W.optional(rest, 201, &W.name/1, nil)
    {schema, rest} = W.optional(rest, 202, &W.name/1, nil)
    {%{name: name, catalog: catalog, schema: schema}, rest}
  end

  defp extra_details(9, rest, depth) do
    {child, rest} = W.required(rest, 200, &parse(&1, depth))
    {size, rest} = W.optional(rest, 201, &W.uint/1, 0)
    {%{child: child, size: size}, rest}
  end

  defp extra_details(_, rest, _), do: W.fail(:unsupported_catalog_extra_type, rest)

  defp child(bytes, depth) do
    {name, rest} = W.required(bytes, 0, &W.name/1)
    {type, rest} = W.required(rest, 1, &parse(&1, depth))
    {%{name: name, type: type}, W.finish(rest)}
  end
end
