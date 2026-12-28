defmodule FormatParser.Document.PDFStream do
  @moduledoc """
  Bounded PDF structural/metadata stream decoding. Supports Flate,
  ASCIIHex, ASCII85 and RunLength filters with 8-bit TIFF/PNG predictors.
  Never decodes page contents or media attachments.
  """
  import Bitwise
  alias FormatParser.Document.PDFSyntax
  @limit 8 * 1024 * 1024
  @whitespace [0, 9, 10, 12, 13, 32]

  @doc "Reads a stream with a resolved length and decodes its supported filter chain."
  @spec decode(binary(), map(), non_neg_integer()) :: {:ok, binary()} | {:error, atom()}
  def decode(file, %{value: dict, stream_offset: offset}, length)
      when is_integer(offset) and is_integer(length) and length >= 0 and length <= @limit and
             offset + length <= byte_size(file) do
    data = binary_part(file, offset, length)
    filters = filter_list(dict["Filter"])
    params = params_list(dict["DecodeParms"])

    cond do
      not endstream?(file, offset + length) -> {:error, :invalid_stream_boundary}
      length(filters) <= 4 -> filter_chain(filters, params, data)
      true -> {:error, :filter_chain_limit}
    end
  end

  def decode(_, _, _), do: {:error, :invalid_or_large_stream}

  defp endstream?(file, offset) do
    suffix = binary_part(file, offset, min(32, byte_size(file) - offset))
    match?({:ok, "endstream", _}, PDFSyntax.token(suffix))
  end

  defp filter_chain(filters, params, data) do
    filters
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, data}, fn {filter, i}, {:ok, body} ->
      filter_step(filter, body, Enum.at(params, i))
    end)
  end

  defp filter_step(filter, body, params) do
    case filter(filter, body, params) do
      {:ok, decoded} when byte_size(decoded) <= @limit -> {:cont, {:ok, decoded}}
      {:ok, _} -> {:halt, {:error, :decoded_stream_limit}}
      error -> {:halt, error}
    end
  end

  defp filter_list(nil), do: []
  defp filter_list(values) when is_list(values), do: values
  defp filter_list(value), do: [value]
  defp params_list(values) when is_list(values), do: values
  defp params_list(value), do: [value]

  defp filter({:name, name}, data, params) when name in ["FlateDecode", "Fl"] do
    with {:ok, decoded} <- inflate(data), do: predictor(decoded, params)
  end

  defp filter({:name, name}, data, _) when name in ["ASCIIHexDecode", "AHx"],
    do: asciihex(data, [], nil, 0)

  defp filter({:name, name}, data, _) when name in ["ASCII85Decode", "A85"],
    do: ascii85(data, [], 0, 0, 0)

  defp filter({:name, name}, data, _) when name in ["RunLengthDecode", "RL"],
    do: runlength(data, [], 0)

  defp filter(_, _, _), do: {:error, :unsupported_filter}

  defp inflate(data) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z)
      result = inflate_batches(z, data, [], 0)
      if match?({:ok, _}, result), do: :zlib.inflateEnd(z)
      result
    catch
      _, _ -> {:error, :invalid_flate_stream}
    after
      :zlib.close(z)
    end
  end

  defp inflate_batches(z, data, acc, size) do
    case :zlib.safeInflate(z, data) do
      {status, out} when status in [:continue, :finished] ->
        previous = size
        size = size + IO.iodata_length(out)

        cond do
          size > @limit -> {:error, :decoded_stream_limit}
          status == :finished -> {:ok, IO.iodata_to_binary(Enum.reverse([out | acc]))}
          size == previous and data == <<>> -> {:error, :invalid_flate_stream}
          true -> inflate_batches(z, <<>>, [out | acc], size)
        end

      _ ->
        {:error, :invalid_flate_stream}
    end
  end

  defp predictor(data, nil), do: {:ok, data}
  defp predictor(data, %{"Predictor" => 1}), do: {:ok, data}

  defp predictor(data, params) when is_map(params) do
    p = Map.get(params, "Predictor", 1)
    colors = Map.get(params, "Colors", 1)
    columns = Map.get(params, "Columns", 1)
    bits = Map.get(params, "BitsPerComponent", 8)

    if p == 1, do: {:ok, data}, else: predictor_rows(data, p, colors, columns, bits)
  end

  defp predictor(_, _), do: {:error, :invalid_predictor}

  defp predictor_rows(data, p, colors, columns, 8)
       when is_integer(colors) and colors in 1..32 and is_integer(columns) and
              columns in 1..65_536 do
    width = colors * columns

    cond do
      width > 65_536 -> {:error, :predictor_row_limit}
      div(byte_size(data), width) > 100_000 -> {:error, :predictor_row_count_limit}
      p == 2 -> rows(data, width, colors, :tiff, <<>>, [])
      p in 10..15 -> rows(data, width, colors, :png, :binary.copy(<<0>>, width), [])
      true -> {:error, :unsupported_predictor}
    end
  end

  defp predictor_rows(_, _, _, _, _), do: {:error, :unsupported_predictor}

  defp rows(<<>>, _, _, _, _, acc), do: {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

  defp rows(data, width, bpp, :tiff, _, acc) when byte_size(data) >= width do
    <<row::binary-size(^width), rest::binary>> = data
    decoded = unfilter(row, :binary.copy(<<0>>, width), bpp, 1)
    rows(rest, width, bpp, :tiff, <<>>, [decoded | acc])
  end

  defp rows(<<type, tail::binary>>, width, bpp, :png, previous, acc)
       when type in 0..4 and byte_size(tail) >= width do
    <<row::binary-size(^width), rest::binary>> = tail
    decoded = unfilter(row, previous, bpp, type)
    rows(rest, width, bpp, :png, decoded, [decoded | acc])
  end

  defp rows(_, _, _, _, _, _), do: {:error, :truncated_predictor_row}

  defp unfilter(row, _, _, 0), do: row

  defp unfilter(row, previous, bpp, type) do
    queue = :queue.from_list(List.duplicate({0, 0}, bpp))
    unfilter(row, previous, queue, type, [])
  end

  defp unfilter(<<>>, <<>>, _, _, acc), do: acc |> Enum.reverse() |> :erlang.list_to_binary()

  defp unfilter(<<v, rest::binary>>, <<up, previous::binary>>, queue, type, acc) do
    {{:value, {left, ul}}, tail} = :queue.out(queue)
    value = v + prediction(type, left, up, ul) &&& 255
    unfilter(rest, previous, :queue.in({value, up}, tail), type, [value | acc])
  end

  defp prediction(1, l, _, _), do: l
  defp prediction(2, _, u, _), do: u
  defp prediction(3, l, u, _), do: div(l + u, 2)

  defp prediction(4, l, u, ul) do
    p = l + u - ul
    a = abs(p - l)
    b = abs(p - u)
    c = abs(p - ul)

    cond do
      a <= b and a <= c -> l
      b <= c -> u
      true -> ul
    end
  end

  defp asciihex(<<?>, _::binary>>, acc, nil, _),
    do: {:ok, acc |> Enum.reverse() |> :erlang.list_to_binary()}

  defp asciihex(<<?>, _::binary>>, acc, n, _),
    do: {:ok, [n * 16 | acc] |> Enum.reverse() |> :erlang.list_to_binary()}

  defp asciihex(<<c, rest::binary>>, acc, pending, size) when c in @whitespace,
    do: asciihex(rest, acc, pending, size)

  defp asciihex(<<c, rest::binary>>, acc, pending, size) when size < @limit do
    case hex(c) do
      n when is_integer(n) and is_nil(pending) -> asciihex(rest, acc, n, size)
      n when is_integer(n) -> asciihex(rest, [pending * 16 + n | acc], nil, size + 1)
      _ -> {:error, :invalid_asciihex}
    end
  end

  defp asciihex(_, _, _, _), do: {:error, :invalid_asciihex}
  defp hex(c) when c in ?0..?9, do: c - ?0
  defp hex(c) when c in ?A..?F, do: c - ?A + 10
  defp hex(c) when c in ?a..?f, do: c - ?a + 10
  defp hex(_), do: nil

  defp ascii85(<<"~>", _::binary>>, acc, 0, 0, _),
    do: {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

  defp ascii85(<<"~>", _::binary>>, acc, value, count, size) when count in 2..4 do
    padded = value * Integer.pow(85, 5 - count) + Integer.pow(85, 5 - count) - 1

    if padded <= 0xFFFFFFFF and size + count - 1 <= @limit,
      do:
        {:ok,
         IO.iodata_to_binary(Enum.reverse([binary_part(<<padded::32>>, 0, count - 1) | acc]))},
      else: {:error, :invalid_ascii85}
  end

  defp ascii85(<<c, rest::binary>>, acc, value, count, size) when c in @whitespace,
    do: ascii85(rest, acc, value, count, size)

  defp ascii85(<<?z, rest::binary>>, acc, 0, 0, size) when size + 4 <= @limit,
    do: ascii85(rest, [<<0::32>> | acc], 0, 0, size + 4)

  defp ascii85(<<c, rest::binary>>, acc, value, 4, size)
       when c in ?!..?u and size + 4 <= @limit do
    n = value * 85 + c - ?!

    if n <= 0xFFFFFFFF,
      do: ascii85(rest, [<<n::32>> | acc], 0, 0, size + 4),
      else: {:error, :invalid_ascii85}
  end

  defp ascii85(<<c, rest::binary>>, acc, value, count, size) when c in ?!..?u and count < 4,
    do: ascii85(rest, acc, value * 85 + c - ?!, count + 1, size)

  defp ascii85(_, _, _, _, _), do: {:error, :invalid_ascii85}

  defp runlength(<<128, _::binary>>, acc, _), do: {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

  defp runlength(<<n, rest::binary>>, acc, size)
       when n < 128 and byte_size(rest) >= n + 1 and size + n + 1 <= @limit do
    count = n + 1
    <<data::binary-size(^count), tail::binary>> = rest
    runlength(tail, [data | acc], size + count)
  end

  defp runlength(<<n, v, rest::binary>>, acc, size) when n > 128 and size + 257 - n <= @limit do
    count = 257 - n
    runlength(rest, [:binary.copy(<<v>>, count) | acc], size + count)
  end

  defp runlength(_, _, _), do: {:error, :invalid_runlength}
end
