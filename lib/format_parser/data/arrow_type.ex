defmodule FormatParser.Data.ArrowType do
  @moduledoc false
  alias FormatParser.Data.FlatBuffer, as: FB

  @type_names %{
    1 => :null,
    2 => :int,
    3 => :floating_point,
    4 => :binary,
    5 => :utf8,
    6 => :bool,
    7 => :decimal,
    8 => :date,
    9 => :time,
    10 => :timestamp,
    11 => :interval,
    12 => :list,
    13 => :struct,
    14 => :union,
    15 => :fixed_size_binary,
    16 => :fixed_size_list,
    17 => :map,
    18 => :duration,
    19 => :large_binary,
    20 => :large_utf8,
    21 => :large_list,
    22 => :run_end_encoded,
    23 => :binary_view,
    24 => :utf8_view,
    25 => :list_view,
    26 => :large_list_view
  }
  @time_units %{0 => :second, 1 => :millisecond, 2 => :microsecond, 3 => :nanosecond}
  @max_items 4096
  @max_name 4096

  @doc false
  @spec parse(non_neg_integer(), map() | nil) :: {:ok, map()} | {:error, atom()}
  def parse(0, _), do: {:error, :arrow_missing_field_type}

  def parse(id, table) when is_map_key(@type_names, id) and is_map(table) do
    name = Map.fetch!(@type_names, id)

    with {:ok, attributes} <- attributes(name, table) do
      {:ok, Map.merge(%{id: id, name: name}, attributes)}
    end
  end

  def parse(id, nil) when is_map_key(@type_names, id), do: {:error, :arrow_missing_type_table}
  def parse(id, _), do: {:ok, %{id: id, name: :unknown}}

  @doc false
  @spec integer(map()) :: {:ok, map()} | {:error, atom()}
  def integer(table) do
    with {:ok, width} <- FB.scalar(table, 0, :i32, 0),
         true <- width in [8, 16, 32, 64],
         {:ok, signed} <- FB.scalar(table, 1, :bool, false) do
      {:ok, %{bit_width: width, signed: signed}}
    else
      false -> {:error, :arrow_invalid_integer_width}
      {:error, _} = error -> error
    end
  end

  defp attributes(:int, table), do: integer(table)

  defp attributes(:floating_point, table) do
    with {:ok, value} <- FB.scalar(table, 0, :i16, 0) do
      {:ok, %{precision: enum(value, %{0 => :half, 1 => :single, 2 => :double})}}
    end
  end

  defp attributes(:decimal, table) do
    with {:ok, precision} <- FB.scalar(table, 0, :i32, 0),
         {:ok, scale} <- FB.scalar(table, 1, :i32, 0),
         {:ok, width} <- FB.scalar(table, 2, :i32, 128),
         true <- valid_decimal?(precision, width) do
      {:ok, %{precision: precision, scale: scale, bit_width: width}}
    else
      false -> {:error, :arrow_invalid_decimal}
      {:error, _} = error -> error
    end
  end

  defp attributes(:date, table) do
    with {:ok, unit} <- FB.scalar(table, 0, :i16, 1) do
      {:ok, %{unit: enum(unit, %{0 => :day, 1 => :millisecond})}}
    end
  end

  defp attributes(:time, table) do
    with {:ok, unit} <- FB.scalar(table, 0, :i16, 1),
         {:ok, width} <- FB.scalar(table, 1, :i32, 32),
         true <- valid_time_width?(unit, width) do
      {:ok, %{unit: enum(unit, @time_units), bit_width: width}}
    else
      false -> {:error, :arrow_invalid_time_width}
      {:error, _} = error -> error
    end
  end

  defp attributes(:timestamp, table) do
    with {:ok, unit} <- FB.scalar(table, 0, :i16, 0),
         {:ok, timezone} <- read_text(table, 1) do
      {:ok, %{unit: enum(unit, @time_units), timezone: timezone}}
    end
  end

  defp attributes(:duration, table) do
    with {:ok, unit} <- FB.scalar(table, 0, :i16, 1) do
      {:ok, %{unit: enum(unit, @time_units)}}
    end
  end

  defp attributes(:interval, table) do
    with {:ok, unit} <- FB.scalar(table, 0, :i16, 0) do
      {:ok, %{unit: enum(unit, %{0 => :year_month, 1 => :day_time, 2 => :month_day_nano})}}
    end
  end

  defp attributes(:union, table) do
    with {:ok, mode} <- FB.scalar(table, 0, :i16, 0),
         {:ok, vector} <- FB.vector(table, 1, 4),
         {:ok, ids} <- scalars(vector, :i32) do
      {:ok, %{mode: enum(mode, %{0 => :sparse, 1 => :dense}), type_ids: ids}}
    end
  end

  defp attributes(:fixed_size_binary, table), do: nonnegative(table, :byte_width)
  defp attributes(:fixed_size_list, table), do: nonnegative(table, :list_size)

  defp attributes(:map, table) do
    with {:ok, sorted} <- FB.scalar(table, 0, :bool, false), do: {:ok, %{keys_sorted: sorted}}
  end

  defp attributes(_, _), do: {:ok, %{}}

  defp valid_decimal?(precision, width) do
    maxima = %{32 => 9, 64 => 18, 128 => 38, 256 => 76}
    precision > 0 and is_map_key(maxima, width) and precision <= Map.fetch!(maxima, width)
  end

  defp valid_time_width?(unit, width) when unit in [0, 1], do: width == 32
  defp valid_time_width?(unit, width) when unit in [2, 3], do: width == 64
  defp valid_time_width?(_, width), do: width in [32, 64]

  defp nonnegative(table, key) do
    with {:ok, width} <- FB.scalar(table, 0, :i32, 0),
         true <- width >= 0 do
      {:ok, %{key => width}}
    else
      false -> {:error, :arrow_negative_fixed_size}
      {:error, _} = error -> error
    end
  end

  @doc false
  @spec enum(integer(), map()) :: atom() | {:unknown, integer()}
  def enum(value, names), do: Map.get(names, value, {:unknown, value})

  @doc false
  @spec read_text(map(), non_neg_integer()) :: {:ok, binary() | nil} | {:error, atom()}
  def read_text(table, index) do
    with {:ok, size} <- FB.string_length(table, index),
         true <- is_nil(size) or size <= @max_name do
      FB.string(table, index)
    else
      false -> {:error, :arrow_name_limit}
      {:error, _} = error -> error
    end
  end

  @doc false
  @spec scalars(map() | nil, atom()) :: {:ok, list() | nil} | {:error, atom()}
  def scalars(nil, _), do: {:ok, nil}

  def scalars(%{count: count} = vector, type) when count <= @max_items do
    scalars(vector, type, 0, [])
  end

  def scalars(_, _), do: {:error, :arrow_schema_vector_limit}

  defp scalars(%{count: count}, _, count, acc), do: {:ok, Enum.reverse(acc)}

  defp scalars(vector, type, i, acc) do
    with {:ok, value} <- FB.element_scalar(vector, i, type) do
      scalars(vector, type, i + 1, [value | acc])
    end
  end
end
