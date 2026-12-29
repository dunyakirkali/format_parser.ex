defmodule FormatParser.Data.DuckDBCatalogWire do
  @moduledoc false
  import Bitwise
  @max_list 4096
  @max_string 1_048_576

  @doc false
  @spec fail(atom(), binary()) :: no_return()
  def fail(reason, rest), do: throw({:duckdb_catalog, reason, rest})

  @doc false
  @spec uint(binary()) :: {non_neg_integer(), binary()}
  def uint(bytes), do: leb(bytes, 0, 0, false)

  @doc false
  @spec sint(binary()) :: {integer(), binary()}
  def sint(bytes), do: leb(bytes, 0, 0, true)

  defp leb(<<byte, rest::binary>>, shift, acc, signed) when shift < 70 do
    value = acc ||| (byte &&& 127) <<< shift

    if (byte &&& 128) != 0 do
      leb(rest, shift + 7, value, signed)
    else
      finish_leb(value, shift, byte, rest, signed)
    end
  end

  defp leb(bytes, _, _, _), do: fail(:invalid_catalog_varint, bytes)

  defp finish_leb(value, shift, byte, rest, true) do
    value = if (byte &&& 64) != 0, do: value - (1 <<< (shift + 7)), else: value

    if value in -0x8000000000000000..0x7FFFFFFFFFFFFFFF,
      do: {value, rest},
      else: fail(:catalog_varint_overflow, rest)
  end

  defp finish_leb(value, _, _, rest, false) do
    if value <= 0xFFFFFFFFFFFFFFFF, do: {value, rest}, else: fail(:catalog_varint_overflow, rest)
  end

  @doc false
  @spec boolean(binary()) :: {boolean(), binary()}
  def boolean(<<0, rest::binary>>), do: {false, rest}
  def boolean(<<1, rest::binary>>), do: {true, rest}
  def boolean(bytes), do: fail(:invalid_catalog_boolean, bytes)

  @doc false
  @spec str(binary()) :: {binary(), binary()}
  def str(bytes) do
    {length, rest} = uint(bytes)

    if length <= @max_string and length <= byte_size(rest) do
      <<value::binary-size(^length), tail::binary>> = rest
      {value, tail}
    else
      fail(:catalog_string_limit_or_truncated, rest)
    end
  end

  @doc false
  @spec name(binary()) :: {binary(), binary()}
  def name(bytes) do
    {value, rest} = str(bytes)

    if byte_size(value) <= 4096 and String.valid?(value),
      do: {:binary.copy(value), rest},
      else: fail(:invalid_catalog_name, rest)
  end

  @doc false
  @spec size(binary()) :: {non_neg_integer(), binary()}
  def size(bytes) do
    {value, rest} = str(bytes)
    {byte_size(value), rest}
  end

  @doc false
  @spec field(binary(), non_neg_integer()) :: binary()
  def field(<<id::little-16, rest::binary>>, id), do: rest
  def field(bytes, _), do: fail(:unexpected_catalog_field, bytes)

  @doc false
  @spec optional(binary(), non_neg_integer(), (binary() -> {term(), binary()}), term()) ::
          {term(), binary()}
  def optional(<<id::little-16, rest::binary>>, id, reader, _default), do: reader.(rest)
  def optional(bytes, _, _, default), do: {default, bytes}

  @doc false
  @spec required(binary(), non_neg_integer(), (binary() -> {term(), binary()})) ::
          {term(), binary()}
  def required(bytes, id, reader), do: bytes |> field(id) |> reader.()

  @doc false
  @spec finish(binary()) :: binary()
  def finish(bytes), do: field(bytes, 65_535)

  @doc false
  @spec list(binary(), (binary() -> {term(), binary()})) :: {list(), binary()}
  def list(bytes, reader) do
    {count, rest} = uint(bytes)

    if count <= @max_list,
      do: list_items(rest, reader, count, []),
      else: fail(:catalog_list_limit, rest)
  end

  defp list_items(rest, _, 0, acc), do: {Enum.reverse(acc), rest}

  defp list_items(rest, reader, left, acc) do
    {value, rest} = reader.(rest)
    list_items(rest, reader, left - 1, [value | acc])
  end

  @doc false
  @spec nullable(binary(), (binary() -> {term(), binary()})) :: {term(), binary()}
  def nullable(bytes, reader) do
    {present, rest} = boolean(bytes)
    if present, do: reader.(rest), else: {nil, rest}
  end

  @doc false
  @spec tags(binary()) :: {non_neg_integer(), binary()}
  def tags(bytes) do
    {items, rest} = list(bytes, &tag/1)
    {length(items), rest}
  end

  defp tag(bytes) do
    {_, rest} = required(bytes, 0, &size/1)
    {_, rest} = required(rest, 1, &size/1)
    {nil, finish(rest)}
  end
end
