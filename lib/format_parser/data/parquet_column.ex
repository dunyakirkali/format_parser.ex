defmodule FormatParser.Data.ParquetColumn do
  @moduledoc "Parquet column chunk and index metadata, without reading data or index pages."
  alias FormatParser.Data.ParquetFields, as: F

  @doc "Describes local or external column chunk and its declared page/index extents."
  @spec parse(term(), non_neg_integer()) :: map()
  def parse(raw, footer_offset) when is_map(raw) do
    external = is_binary(raw[1]) and raw[1] != ""
    location = if external, do: :external, else: :local
    column = metadata(raw[3], location, footer_offset)
    offset_index = extent(raw[4], raw[5], location, footer_offset)
    column_index = extent(raw[6], raw[7], location, footer_offset)
    encrypted = is_map(raw[8]) or is_binary(raw[9])

    %{
      file_path: F.text(raw[1]),
      location: location,
      file_offset: F.count(raw[2]),
      metadata: column,
      offset_index: offset_index,
      column_index: column_index,
      encryption: crypto(raw[8]),
      encrypted_metadata: F.bytes(raw[9]),
      encrypted: encrypted,
      valid:
        valid_column?(column, raw[2], encrypted) and valid_extent?(offset_index) and
          valid_extent?(column_index)
    }
  end

  def parse(_, _), do: %{valid: false, metadata: nil, encrypted: false, location: :unknown}

  defp metadata(raw, location, footer) when is_map(raw) do
    page = F.count(raw[9])
    dict = F.count(raw[11])
    size = F.count(raw[7])
    values = F.count(raw[5])
    start = first_page(page, dict, values)

    data_extent =
      if start == nil and values == 0 and size == 0,
        do: nil,
        else: extent(start, size, location, footer)

    bloom = extent(raw[14], raw[15], location, footer)
    type = F.enum(:physical, raw[1])
    path = F.list(raw[3], &F.text/1)
    codec = F.enum(:codec, raw[4])
    encodings = F.list(raw[2], &F.enum(:encoding, &1))
    uncompressed = F.count(raw[6])

    %{
      physical_type: type,
      encodings: encodings,
      path: path,
      codec: codec,
      num_values: values,
      total_uncompressed_size: uncompressed,
      total_compressed_size: size,
      data_page_offset: page,
      dictionary_page_offset: dict,
      index_page_offset: F.count(raw[10]),
      data_extent: data_extent,
      bloom_filter: bloom,
      statistics: stats(raw[12]),
      encoding_statistics: F.list(raw[13], &encoding_stats/1),
      size_statistics: size_stats(raw[16]),
      geospatial_statistics: geo(raw[17]),
      key_value_metadata: F.key_values(raw[8]),
      valid:
        required?(type, path, codec, encodings, values, uncompressed, size, page) and
          valid_extent?(data_extent) and valid_extent?(bloom)
    }
  end

  defp metadata(_, _, _), do: nil

  defp first_page(0, dict, 0), do: dict
  defp first_page(page, dict, _) when is_integer(page) and is_integer(dict), do: min(page, dict)
  defp first_page(page, dict, _), do: page || dict

  defp required?(type, path, codec, encodings, values, uncompressed, size, page) do
    not is_nil(type) and not is_nil(codec) and is_list(path) and path != [] and
      Enum.all?(path, &is_binary/1) and
      is_list(encodings) and Enum.all?(encodings, &(not is_nil(&1))) and
      Enum.all?([values, uncompressed, size, page], &is_integer/1)
  end

  defp valid_column?(column, offset, encrypted) do
    is_integer(F.count(offset)) and
      ((is_map(column) and column.valid) or (is_nil(column) and encrypted))
  end

  @doc "Describes a declared extent; external file offsets are not resolved or bounds-checked."
  @spec extent(term(), term(), atom(), non_neg_integer()) :: map() | nil
  def extent(nil, nil, _, _), do: nil

  def extent(offset, size, location, footer) do
    start = F.count(offset)
    length = F.count(size)

    in_bounds =
      if not is_nil(size) and is_nil(length),
        do: false,
        else: extent_bounds(start, length, location, footer)

    %{
      offset: start,
      length: length,
      end_offset: if(is_integer(start) and is_integer(length), do: start + length),
      in_bounds: in_bounds
    }
  end

  defp extent_bounds(nil, _, _, _), do: false
  defp extent_bounds(_, _, :external, _), do: nil
  defp extent_bounds(start, nil, _, footer), do: start >= 4 and start < footer
  defp extent_bounds(start, length, _, footer), do: start >= 4 and start + length <= footer

  defp valid_extent?(nil), do: true
  defp valid_extent?(extent), do: extent.in_bounds != false

  defp stats(raw) when is_map(raw) do
    %{
      legacy_max: F.bytes(raw[1]),
      legacy_min: F.bytes(raw[2]),
      null_count: F.count(raw[3]),
      distinct_count: F.count(raw[4]),
      max_value: F.bytes(raw[5]),
      min_value: F.bytes(raw[6]),
      max_value_exact: F.bool(raw[7]),
      min_value_exact: F.bool(raw[8]),
      nan_count: F.count(raw[9])
    }
  end

  defp stats(_), do: nil

  defp encoding_stats(raw) when is_map(raw),
    do: %{
      page_type: F.enum(:page, raw[1]),
      encoding: F.enum(:encoding, raw[2]),
      page_count: F.count(raw[3])
    }

  defp encoding_stats(_), do: nil

  defp size_stats(raw) when is_map(raw) do
    %{
      unencoded_byte_array_data_bytes: F.count(raw[1]),
      repetition_level_histogram: F.list(raw[2], &F.count/1),
      definition_level_histogram: F.list(raw[3], &F.count/1)
    }
  end

  defp size_stats(_), do: nil

  defp geo(raw) when is_map(raw),
    do: %{bounding_box_present: is_map(raw[1]), geospatial_types: F.list(raw[2], &F.integer/1)}

  defp geo(_), do: nil

  defp crypto(%{1 => _} = raw) when map_size(raw) == 1, do: %{key: :footer}

  defp crypto(%{2 => value} = raw) when map_size(raw) == 1 and is_map(value),
    do: %{key: :column, path: F.list(value[1], &F.text/1), key_metadata: F.bytes(value[2])}

  defp crypto(raw) when is_map(raw), do: %{key: :unknown}
  defp crypto(_), do: nil
end
