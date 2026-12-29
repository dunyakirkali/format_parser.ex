defmodule FormatParser.Data.FlatBuffer do
  @moduledoc """
  Bounded, read-only FlatBuffers wire-format accessors for Arrow IPC metadata.
  Field indexes are zero-based. Missing fields are distinct from malformed
  fields. Callers must bound the total recursive traversal and returned data.
  No schema-generated code or runtime dependency is needed.
  """

  import Bitwise

  @max_input 8 * 1024 * 1024
  @max_string 1024 * 1024
  @max_elements 100_000
  @max_width 256

  @type table_ref :: map()
  @type vector_ref :: map()
  @type scalar_type :: :u8 | :i8 | :u16 | :i16 | :u32 | :i32 | :u64 | :i64 | :bool | :f32 | :f64
  @type result(value) :: {:ok, value} | {:error, atom()}

  @doc "Read the root table from a complete, bounded FlatBuffer metadata binary."
  @spec root(binary()) :: result(table_ref())
  def root(bytes) when is_binary(bytes) and byte_size(bytes) <= @max_input do
    with {:ok, pos} <- forward(bytes, 0, 4), do: read_table(bytes, pos)
  end

  def root(_), do: {:error, :flatbuffer_input_limit}

  @doc "Read an inline scalar, returning the supplied default for an absent field."
  @spec scalar(table_ref(), non_neg_integer(), scalar_type(), term()) :: result(term())
  def scalar(table, index, type, default \\ nil) do
    with {:ok, width} <- scalar_width(type),
         {:ok, pos} <- field(table, index, width) do
      if is_nil(pos), do: {:ok, default}, else: scalar_at(table.bytes, pos, type, width)
    end
  end

  @doc "Resolve a table offset, or return nil for an absent field."
  @spec table(table_ref(), non_neg_integer()) :: result(table_ref() | nil)
  def table(parent, index), do: reference(parent, index, &read_table/2)

  @doc "Resolve a length-delimited, null-terminated UTF-8 string."
  @spec string(table_ref(), non_neg_integer()) :: result(binary() | nil)
  def string(parent, index), do: reference(parent, index, &read_string/2)

  @doc "Resolve and validate a string extent without decoding or copying its payload bytes."
  @spec string_length(table_ref(), non_neg_integer()) :: result(non_neg_integer() | nil)
  def string_length(parent, index), do: reference(parent, index, &read_string_length/2)

  @doc "Resolve a vector with the specified inline element width in bytes."
  @spec vector(table_ref(), non_neg_integer(), pos_integer()) :: result(vector_ref() | nil)
  def vector(parent, index, width) when is_integer(width) and width in 1..@max_width,
    do: reference(parent, index, &read_vector(&1, &2, width))

  def vector(_, _, _), do: {:error, :flatbuffer_element_width}

  @doc "Read a scalar vector element without traversing unrelated entries."
  @spec element_scalar(vector_ref(), non_neg_integer(), scalar_type()) :: result(term())
  def element_scalar(vector, index, type) do
    with {:ok, width} <- scalar_width(type),
         {:ok, pos} <- element(vector, index, width) do
      scalar_at(vector.bytes, pos, type, width)
    end
  end

  @doc "Resolve a table referenced by a four-byte vector element."
  @spec element_table(vector_ref(), non_neg_integer()) :: result(table_ref())
  def element_table(vector, index), do: vector_reference(vector, index, &read_table/2)

  @doc "Resolve a UTF-8 string referenced by a four-byte vector element."
  @spec element_string(vector_ref(), non_neg_integer()) :: result(binary())
  def element_string(vector, index), do: vector_reference(vector, index, &read_string/2)

  @doc "Validate a referenced string vector element and return its byte length only."
  @spec element_string_length(vector_ref(), non_neg_integer()) :: result(non_neg_integer())
  def element_string_length(vector, index),
    do: vector_reference(vector, index, &read_string_length/2)

  @doc "Return exactly the inline bytes of a single bounded vector struct."
  @spec element_struct(vector_ref(), non_neg_integer()) :: result(binary())
  def element_struct(vector, index) do
    with {:ok, pos} <- element(vector, index, vector.width) do
      {:ok, :binary.copy(binary_part(vector.bytes, pos, vector.width))}
    end
  end

  defp read_table(bytes, pos) do
    with true <- rem(pos, 4) == 0,
         {:ok, <<delta::little-signed-32>>} <- slice(bytes, pos, 4),
         vtable = pos - delta,
         {:ok, <<vsize::little-16, osize::little-16>>} <- slice(bytes, vtable, 4),
         true <- valid_extent?(bytes, pos, osize, vtable, vsize) do
      {:ok, %{bytes: bytes, pos: pos, vtable: vtable, vtable_size: vsize, object_size: osize}}
    else
      _ -> {:error, :flatbuffer_table_extent}
    end
  end

  defp valid_extent?(bytes, pos, osize, vtable, vsize) do
    vtable >= 4 and rem(vtable, 2) == 0 and vsize >= 4 and rem(vsize, 2) == 0 and osize >= 4 and
      pos + osize <= byte_size(bytes) and vtable + vsize <= byte_size(bytes) and
      (vtable + vsize <= pos or pos + osize <= vtable)
  end

  defp field(table, index, width) when is_integer(index) and index >= 0 do
    entry = 4 + index * 2

    if entry + 2 > table.vtable_size do
      {:ok, nil}
    else
      <<offset::little-16>> = binary_part(table.bytes, table.vtable + entry, 2)
      field_position(table, offset, width)
    end
  end

  defp field(_, _, _), do: {:error, :flatbuffer_field_index}

  defp field_position(_, 0, _), do: {:ok, nil}

  defp field_position(table, offset, width) do
    if offset >= 4 and offset + width <= table.object_size do
      {:ok, table.pos + offset}
    else
      {:error, :flatbuffer_field_extent}
    end
  end

  defp reference(table, index, decoder) do
    case field(table, index, 4) do
      {:ok, nil} -> {:ok, nil}
      {:ok, pos} -> follow(table.bytes, pos, table.pos + table.object_size, decoder)
      error -> error
    end
  end

  defp vector_reference(vector, index, decoder) do
    with {:ok, pos} <- element(vector, index, 4) do
      follow(vector.bytes, pos, vector.pos + vector.count * vector.width, decoder)
    end
  end

  defp follow(bytes, pos, minimum, decoder) do
    with {:ok, target} <- forward(bytes, pos, minimum), do: decoder.(bytes, target)
  end

  defp forward(bytes, pos, minimum) do
    with true <- rem(pos, 4) == 0,
         {:ok, <<offset::little-32>>} <- slice(bytes, pos, 4),
         true <- offset >= 4,
         target = pos + offset,
         true <- target >= minimum and rem(target, 4) == 0 and target + 4 <= byte_size(bytes) do
      {:ok, target}
    else
      _ -> {:error, :flatbuffer_offset}
    end
  end

  defp read_string(bytes, pos) do
    with {:ok, length} <- read_string_length(bytes, pos),
         value = binary_part(bytes, pos + 4, length),
         true <- String.valid?(value) do
      {:ok, :binary.copy(value)}
    else
      _ -> {:error, :flatbuffer_string}
    end
  end

  defp read_string_length(bytes, pos) do
    with {:ok, <<length::little-32>>} <- slice(bytes, pos, 4),
         true <- length <= @max_string and pos + 4 + length < byte_size(bytes),
         true <- :binary.at(bytes, pos + 4 + length) == 0 do
      {:ok, length}
    else
      _ -> {:error, :flatbuffer_string}
    end
  end

  defp read_vector(bytes, pos, width) do
    with {:ok, <<count::little-32>>} <- slice(bytes, pos, 4),
         true <- count <= @max_elements,
         true <- pos + 4 + count * width <= byte_size(bytes) do
      {:ok, %{bytes: bytes, pos: pos + 4, count: count, width: width}}
    else
      _ -> {:error, :flatbuffer_vector_extent}
    end
  end

  defp element(%{count: count, width: width, pos: pos}, index, width)
       when is_integer(index) and index >= 0 and index < count,
       do: {:ok, pos + index * width}

  defp element(_, _, _), do: {:error, :flatbuffer_vector_index}

  defp scalar_width(type) when type in [:u8, :i8, :bool], do: {:ok, 1}
  defp scalar_width(type) when type in [:u16, :i16], do: {:ok, 2}
  defp scalar_width(type) when type in [:u32, :i32, :f32], do: {:ok, 4}
  defp scalar_width(type) when type in [:u64, :i64, :f64], do: {:ok, 8}
  defp scalar_width(_), do: {:error, :flatbuffer_scalar_type}

  defp scalar_at(bytes, pos, type, width) do
    with true <- rem(pos, width) == 0,
         {:ok, data} <- slice(bytes, pos, width) do
      decode_scalar(data, type)
    else
      _ -> {:error, :flatbuffer_scalar_extent}
    end
  end

  defp decode_scalar(<<value>>, :bool) when value in [0, 1], do: {:ok, value == 1}
  defp decode_scalar(_, :bool), do: {:error, :flatbuffer_bool}
  defp decode_scalar(<<value::little-unsigned-8>>, :u8), do: {:ok, value}
  defp decode_scalar(<<value::little-signed-8>>, :i8), do: {:ok, value}
  defp decode_scalar(<<value::little-unsigned-16>>, :u16), do: {:ok, value}
  defp decode_scalar(<<value::little-signed-16>>, :i16), do: {:ok, value}
  defp decode_scalar(<<value::little-unsigned-32>>, :u32), do: {:ok, value}
  defp decode_scalar(<<value::little-signed-32>>, :i32), do: {:ok, value}
  defp decode_scalar(<<value::little-unsigned-64>>, :u64), do: {:ok, value}
  defp decode_scalar(<<value::little-signed-64>>, :i64), do: {:ok, value}

  defp decode_scalar(<<bits::little-32>> = data, :f32) do
    if band(bits, 0x7F800000) == 0x7F800000,
      do: nonfinite(bits, 23, 31),
      else: finite_float(data, 32)
  end

  defp decode_scalar(<<bits::little-64>> = data, :f64) do
    if band(bits, 0x7FF0000000000000) == 0x7FF0000000000000,
      do: nonfinite(bits, 52, 63),
      else: finite_float(data, 64)
  end

  defp nonfinite(bits, mantissa, sign) do
    cond do
      band(bits, (1 <<< mantissa) - 1) != 0 -> {:ok, :nan}
      bits >>> sign == 1 -> {:ok, :negative_infinity}
      true -> {:ok, :positive_infinity}
    end
  end

  defp finite_float(data, width) do
    <<value::little-float-size(^width)>> = data
    {:ok, value}
  end

  defp slice(bytes, pos, size) when pos >= 0 and size >= 0 and pos + size <= byte_size(bytes),
    do: {:ok, binary_part(bytes, pos, size)}

  defp slice(_, _, _), do: {:error, :flatbuffer_extent}
end
