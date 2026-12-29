defmodule FormatParser.Data.ParquetFields do
  @moduledoc "Inert Parquet Thrift metadata field conversions and enum descriptors."
  @physical %{
    0 => :boolean,
    1 => :int32,
    2 => :int64,
    3 => :int96,
    4 => :float,
    5 => :double,
    6 => :byte_array,
    7 => :fixed_len_byte_array
  }
  @converted %{
    0 => :utf8,
    1 => :map,
    2 => :map_key_value,
    3 => :list,
    4 => :enum,
    5 => :decimal,
    6 => :date,
    7 => :time_millis,
    8 => :time_micros,
    9 => :timestamp_millis,
    10 => :timestamp_micros,
    11 => :uint8,
    12 => :uint16,
    13 => :uint32,
    14 => :uint64,
    15 => :int8,
    16 => :int16,
    17 => :int32,
    18 => :int64,
    19 => :json,
    20 => :bson,
    21 => :interval
  }
  @logical %{
    1 => :string,
    2 => :map,
    3 => :list,
    4 => :enum,
    5 => :decimal,
    6 => :date,
    7 => :time,
    8 => :timestamp,
    10 => :integer,
    11 => :unknown,
    12 => :json,
    13 => :bson,
    14 => :uuid,
    15 => :float16,
    16 => :variant,
    17 => :geometry,
    18 => :geography,
    19 => :file,
    20 => :finite_vector
  }
  @encodings %{
    0 => :plain,
    2 => :plain_dictionary,
    3 => :rle,
    4 => :bit_packed,
    5 => :delta_binary_packed,
    6 => :delta_length_byte_array,
    7 => :delta_byte_array,
    8 => :rle_dictionary,
    9 => :byte_stream_split,
    10 => :alp
  }
  @codecs %{
    0 => :uncompressed,
    1 => :snappy,
    2 => :gzip,
    3 => :lzo,
    4 => :brotli,
    5 => :lz4,
    6 => :zstd,
    7 => :lz4_raw
  }
  @repetition %{0 => :required, 1 => :optional, 2 => :repeated}
  @page %{0 => :data_page, 1 => :index_page, 2 => :dictionary_page, 3 => :data_page_v2}

  @doc "Returns a supported enumeration or the unrecognized numeric value as a descriptor."
  @spec enum(atom(), term()) :: term()
  def enum(:physical, value), do: lookup(@physical, value)
  def enum(:converted, value), do: lookup(@converted, value)
  def enum(:encoding, value), do: lookup(@encodings, value)
  def enum(:codec, value), do: lookup(@codecs, value)
  def enum(:repetition, value), do: lookup(@repetition, value)
  def enum(:page, value), do: lookup(@page, value)

  def enum(:column_order, value),
    do: lookup(%{1 => :type_defined, 2 => :ieee754_total, 3 => :int96_timestamp}, value)

  def enum(:time_unit, value), do: lookup(%{1 => :millis, 2 => :micros, 3 => :nanos}, value)

  def enum(:edge, value),
    do:
      lookup(%{0 => :spherical, 1 => :vincenty, 2 => :thomas, 3 => :andoyer, 4 => :karney}, value)

  defp lookup(_, nil), do: nil
  defp lookup(map, value) when is_integer(value), do: Map.get(map, value, {:unknown, value})
  defp lookup(_, _), do: nil

  @doc "Accepts bounded UTF-8 metadata text; never returns unbounded or invalid bytes."
  @spec text(term()) :: String.t() | nil
  def text(value) when is_binary(value) and byte_size(value) <= 4096 do
    if String.valid?(value), do: value
  end

  def text(_), do: nil

  @doc "Returns a nonnegative integer for valid counts, lengths or offsets."
  @spec count(term()) :: non_neg_integer() | nil
  def count(value) when is_integer(value) and value >= 0, do: value
  def count(_), do: nil

  @doc "Returns a signed integer or nil for another field type."
  @spec integer(term()) :: integer() | nil
  def integer(value) when is_integer(value), do: value
  def integer(_), do: nil

  @doc "Returns a boolean only for a valid Thrift boolean."
  @spec bool(term()) :: boolean() | nil
  def bool(value) when is_boolean(value), do: value
  def bool(_), do: nil

  @doc "Describes a binary without returning its potentially sensitive contents."
  @spec bytes(term()) :: map() | nil
  def bytes(value) when is_binary(value), do: %{byte_length: byte_size(value)}
  def bytes(_), do: nil

  @doc "Converts a list safely, leaving absence distinct from an empty list."
  @spec list(term(), (term() -> term())) :: list() | nil
  def list(value, fun) when is_list(value), do: Enum.map(value, fun)
  def list(_, _), do: nil

  @doc "Extracts a logical type union and type-specific ancillary metadata."
  @spec logical(term()) :: map() | nil
  def logical(map) when is_map(map) and map_size(map) == 1 do
    [{id, detail}] = Map.to_list(map)
    type = lookup(@logical, id)
    %{type: type, parameters: logical_params(type, detail)}
  end

  def logical(_), do: nil

  defp logical_params(:decimal, detail) when is_map(detail),
    do: %{scale: integer(detail[1]), precision: count(detail[2])}

  defp logical_params(type, detail) when type in [:time, :timestamp] and is_map(detail),
    do: %{adjusted_to_utc: bool(detail[1]), unit: union(detail[2], :time_unit)}

  defp logical_params(:integer, detail) when is_map(detail),
    do: %{bit_width: count(detail[1]), signed: bool(detail[2])}

  defp logical_params(:variant, detail) when is_map(detail),
    do: %{specification_version: count(detail[1])}

  defp logical_params(type, detail) when type in [:geometry, :geography] and is_map(detail),
    do: %{crs: text(detail[1]), edge_interpolation: enum(:edge, detail[2])}

  defp logical_params(:finite_vector, detail) when is_map(detail),
    do: %{element_count: count(detail[1])}

  defp logical_params(_, _), do: %{}

  @doc "Returns the enumerated type of a single-member Thrift union."
  @spec union(term(), atom()) :: term()
  def union(value, category) when is_map(value) and map_size(value) == 1 do
    [{id, _}] = Map.to_list(value)
    enum(category, id)
  end

  def union(_, _), do: nil

  @doc "Metadata key names and value descriptors; arbitrary value content is not returned."
  @spec key_values(term()) :: list() | nil
  def key_values(value), do: list(value, &key_value/1)

  defp key_value(value) when is_map(value),
    do: %{key: text(value[1]), value: bytes(value[2]), value_present: is_binary(value[2])}

  defp key_value(_), do: nil

  @doc "Describes encryption algorithm and AAD presence, without exposing cryptographic metadata bytes."
  @spec encryption(term()) :: map() | nil
  def encryption(value) when is_map(value) and map_size(value) == 1 do
    [{id, params}] = Map.to_list(value)
    alg = lookup(%{1 => :aes_gcm_v1, 2 => :aes_gcm_ctr_v1}, id)

    %{
      algorithm: alg,
      aad_prefix: bytes(field(params, 1)),
      aad_file_unique: bytes(field(params, 2)),
      supply_aad_prefix: bool(field(params, 3))
    }
  end

  def encryption(_), do: nil

  @doc "Reads a field only from a Thrift struct."
  @spec field(term(), integer()) :: term()
  def field(value, key) when is_map(value), do: Map.get(value, key)
  def field(_, _), do: nil
end
