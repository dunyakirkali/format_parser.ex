defmodule FormatParser.Metadata.GeoTIFF do
  @moduledoc """
  Decodes the GeoTIFF key directory and its SHORT, DOUBLE and ASCII parameter
  references. Key IDs and their original locations are retained; coordinate
  reference systems and projections are not evaluated.
  """
  @max_keys 1024
  @max_values 65_536

  @doc "Reads GeoTIFF keys from the typed entries of a single TIFF directory."
  @spec parse([map()]) :: nil | {:ok, map()} | {:error, atom()}
  def parse(entries) do
    fields = Map.new(entries, &{&1.tag, &1})

    case Map.get(fields, 34_735) do
      nil -> nil
      %{type: 3, value: values} -> decode(values, fields)
      _ -> {:error, :invalid_geo_key_directory}
    end
  end

  defp decode([1, 1, minor, count | rest] = values, fields)
       when minor in [0, 1] and count <= @max_keys and length(rest) >= count * 4 do
    arrays = %{
      34_735 => List.to_tuple(values),
      34_736 => doubles(fields),
      34_737 => ascii(fields)
    }

    entries = rest |> Enum.take(count * 4) |> Enum.chunk_every(4)
    {keys, _} = Enum.map_reduce(entries, @max_values, &key(&1, &2, arrays))
    {:ok, %{version: 1, revision: {1, minor}, keys: keys}}
  end

  defp decode(_, _), do: {:error, :invalid_geo_key_directory}

  defp doubles(fields) do
    case fields[34_736] do
      %{type: 12, value: value} -> List.to_tuple(List.wrap(value))
      _ -> nil
    end
  end

  defp ascii(fields) do
    case fields[34_737] do
      %{type: 2, value: value} when is_binary(value) -> value
      _ -> nil
    end
  end

  defp key([id, location, count, offset], budget, arrays) do
    result = %{id: id, tag_location: location, count: count, value_offset: offset}

    case resolve(location, count, offset, budget, arrays) do
      {:ok, value} -> {Map.put(result, :value, value), budget - count}
      {:error, reason} -> {Map.put(result, :error, reason), budget}
    end
  end

  defp resolve(_, count, _, budget, _) when count > budget, do: {:error, :value_limit}
  defp resolve(0, 1, offset, _, _), do: {:ok, offset}

  defp resolve(location, count, offset, _, arrays)
       when location in [34_735, 34_736] and count > 0 do
    case arrays[location] do
      tuple when is_tuple(tuple) and offset + count <= tuple_size(tuple) ->
        values = for i <- offset..(offset + count - 1), do: elem(tuple, i)
        {:ok, if(count == 1, do: hd(values), else: values)}

      _ ->
        {:error, :invalid_parameter_range}
    end
  end

  defp resolve(34_737, count, offset, _, arrays) when count > 0 do
    case arrays[34_737] do
      binary when is_binary(binary) and offset + count <= byte_size(binary) ->
        {:ok, :binary.copy(binary_part(binary, offset, count))}

      _ ->
        {:error, :invalid_parameter_range}
    end
  end

  defp resolve(_, _, _, _, _), do: {:error, :invalid_key_reference}
end
