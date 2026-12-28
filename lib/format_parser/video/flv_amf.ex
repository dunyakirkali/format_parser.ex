defmodule FormatParser.Video.FLVAMF do
  @moduledoc """
  Bounded AMF0 value reader for FLV script and Enhanced RTMP packet metadata.
  Objects are inert ordered properties; references are never resolved.
  """
  @max_values 8192
  @max_depth 16
  @max_text 8192
  @max_array 4096

  @doc "Reads successive AMF0 values, retaining metadata decoded before an incomplete value."
  @spec read(binary()) :: %{values: [term()], complete: boolean()}
  def read(data) do
    {values, complete} = values(data, @max_values, [])
    %{values: values, complete: complete}
  end

  @doc "Returns an object's last-value-per-name view while retaining order in the original value."
  @spec properties(term()) :: map()
  def properties(%{properties: pairs}), do: Map.new(pairs)
  def properties(_), do: %{}

  defp values(<<>>, _, acc), do: {Enum.reverse(acc), true}

  defp values(data, budget, acc) do
    {value, rest, remaining, complete} = value(data, budget, 0)

    if complete,
      do: values(rest, remaining, [value | acc]),
      else: {Enum.reverse([value | acc]), false}
  end

  defp value(<<type, data::binary>>, budget, depth) when budget > 0 and depth < @max_depth,
    do: decode(type, data, budget - 1, depth)

  defp value(data, budget, _), do: {%{kind: :limit_or_truncation}, data, budget, false}

  defp decode(0, <<bits::64, rest::binary>>, budget, _), do: {number(bits), rest, budget, true}
  defp decode(1, <<v, rest::binary>>, budget, _), do: {v != 0, rest, budget, true}
  defp decode(2, <<size::16, rest::binary>>, budget, _), do: string(rest, size, budget)
  defp decode(3, data, budget, depth), do: object(data, budget, depth, %{kind: :object})
  defp decode(5, data, budget, _), do: {nil, data, budget, true}
  defp decode(6, data, budget, _), do: {:undefined, data, budget, true}

  defp decode(7, <<index::16, rest::binary>>, budget, _),
    do: {%{kind: :reference, index: index}, rest, budget, true}

  defp decode(8, <<count::32, rest::binary>>, budget, depth),
    do: object(rest, budget, depth, %{kind: :ecma_array, declared_count: count})

  defp decode(10, <<count::32, rest::binary>>, budget, depth) do
    {values, tail, remaining, complete} = array(rest, count, budget, depth + 1, @max_array, [])
    {%{kind: :strict_array, declared_count: count, values: values}, tail, remaining, complete}
  end

  defp decode(11, <<bits::64, offset::signed-16, rest::binary>>, budget, _),
    do:
      {%{kind: :date, milliseconds_since_epoch: number(bits), timezone_offset_minutes: offset},
       rest, budget, true}

  defp decode(12, <<size::32, rest::binary>>, budget, _), do: string(rest, size, budget)
  defp decode(13, data, budget, _), do: {:unsupported, data, budget, true}

  defp decode(15, <<size::32, rest::binary>>, budget, _) do
    {value, tail, remaining, complete} = string(rest, size, budget)
    {%{kind: :xml, value: value}, tail, remaining, complete}
  end

  defp decode(16, <<size::16, rest::binary>>, budget, depth) do
    case string(rest, size, budget) do
      {class, tail, remaining, true} ->
        object(tail, remaining, depth, %{kind: :typed_object, class: class})

      error ->
        error
    end
  end

  defp decode(type, data, budget, _),
    do: {%{kind: :unsupported_or_truncated, type: type}, data, budget, false}

  defp number(bits) do
    case <<bits::64>> do
      <<n::float-64>> -> n
      _ -> %{kind: :non_finite, bits: bits}
    end
  end

  defp string(data, size, budget) when size <= byte_size(data) do
    <<value::binary-size(^size), rest::binary>> = data

    text =
      cond do
        size > @max_text ->
          %{kind: :text_limit, size: size}

        String.valid?(value) ->
          :binary.copy(value)

        true ->
          %{
            kind: :invalid_utf8,
            size: size,
            prefix: :binary.copy(binary_part(value, 0, min(4096, size)))
          }
      end

    {text, rest, budget, true}
  end

  defp string(data, size, budget),
    do: {%{kind: :truncated_string, declared_size: size}, data, budget, false}

  defp object(data, budget, depth, base) do
    {pairs, rest, remaining, complete} = pairs(data, budget, depth + 1, [])
    {Map.put(base, :properties, pairs), rest, remaining, complete}
  end

  defp pairs(<<0::16, 9, rest::binary>>, budget, _, acc),
    do: {Enum.reverse(acc), rest, budget, true}

  defp pairs(<<size::16, data::binary>>, budget, depth, acc)
       when budget > 0 and depth < @max_depth do
    case string(data, size, budget) do
      {name, rest, remaining, true} ->
        {value, tail, left, complete} = value(rest, remaining, depth)

        if complete,
          do: pairs(tail, left, depth, [{name, value} | acc]),
          else: {Enum.reverse([{name, value} | acc]), tail, left, false}

      _ ->
        {Enum.reverse(acc), data, budget, false}
    end
  end

  defp pairs(data, budget, _, acc), do: {Enum.reverse(acc), data, budget, false}

  defp array(data, 0, budget, _, _, acc), do: {Enum.reverse(acc), data, budget, true}
  defp array(data, _, budget, _, 0, acc), do: {Enum.reverse(acc), data, budget, false}

  defp array(data, count, budget, depth, limit, acc) do
    {value, rest, left, complete} = value(data, budget, depth)

    if complete,
      do: array(rest, count - 1, left, depth, limit - 1, [value | acc]),
      else: {Enum.reverse([value | acc]), rest, left, false}
  end
end
