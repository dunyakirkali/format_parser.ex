defmodule FormatParser.Document.PDFSyntax do
  @moduledoc """
  Bounded PDF lexical/direct-object reader (ISO 32000-1, §7.2–7.3).
  Names remain binaries, indirect references remain inert tuples, and
  stream payloads are not interpreted by the lexical reader.
  """
  @whitespace [0, 9, 10, 12, 13, 32]
  @delimiters [?(, ?), ?<, ?>, ?[, ?], ?{, ?}, ?/, ?%]
  @depth 32
  @tokens 16_384
  @text_limit 16_384
  @window 1_048_576

  @doc "Reads one direct PDF value, returning its unread suffix."
  @spec value(binary()) :: {:ok, term(), binary()} | :error
  def value(data) do
    case parse(data, @tokens, 0) do
      {:ok, value, rest, _} -> {:ok, value, rest}
      _ -> :error
    end
  end

  @doc "Reads an indirect object at its declared byte offset; stream data is represented by its offset."
  @spec indirect(binary(), non_neg_integer()) :: {:ok, map()} | :error
  def indirect(file, offset)
      when is_integer(offset) and offset >= 0 and offset < byte_size(file) do
    data = binary_part(file, offset, min(@window, byte_size(file) - offset))

    with {:ok, n, rest} <- unsigned(data),
         {:ok, g, rest} <- unsigned(rest),
         {:ok, "obj", rest} <- token(rest),
         {:ok, value, tail} <- value(rest) do
      case object_tail(value, tail, offset + byte_size(data) - byte_size(tail), n, g) do
        {:ok, object} ->
          {:ok,
           Map.put(
             object,
             :parsed_size,
             (object.stream_offset || offset + byte_size(data) - byte_size(tail)) - offset
           )}

        :error ->
          :error
      end
    else
      _ -> :error
    end
  end

  def indirect(_, _), do: :error

  defp object_tail(value, tail, offset, n, g) do
    case token(tail) do
      {:ok, "endobj", _} ->
        {:ok, %{number: n, generation: g, value: value, stream_offset: nil}}

      {:ok, "stream", rest} when is_map(value) ->
        case stream_start(rest) do
          {:ok, body} ->
            {:ok,
             %{
               number: n,
               generation: g,
               value: value,
               stream_offset: offset + byte_size(tail) - byte_size(body)
             }}

          _ ->
            :error
        end

      _ ->
        :error
    end
  end

  defp stream_start(<<"\r\n", rest::binary>>), do: {:ok, rest}
  defp stream_start(<<"\n", rest::binary>>), do: {:ok, rest}
  defp stream_start(_), do: :error

  @doc "Skips PDF whitespace and comments."
  @spec skip(binary()) :: binary()
  def skip(<<c, rest::binary>>) when c in @whitespace, do: skip(rest)
  def skip(<<?%, rest::binary>>), do: skip(comment(rest))
  def skip(data), do: data

  defp comment(<<c, rest::binary>>) when c in [10, 13], do: rest
  defp comment(<<_, rest::binary>>), do: comment(rest)
  defp comment(<<>>), do: <<>>

  @doc "Reads one bounded non-delimiter token."
  @spec token(binary()) :: {:ok, binary(), binary()} | :error
  def token(data), do: word(skip(data), 0)

  defp word(data, count) when count <= 256 do
    if count < byte_size(data) and :binary.at(data, count) not in @whitespace and
         :binary.at(data, count) not in @delimiters do
      word(data, count + 1)
    else
      if count > 0,
        do: {:ok, binary_part(data, 0, count), binary_part(data, count, byte_size(data) - count)},
        else: :error
    end
  end

  defp word(_, _), do: :error

  @doc "Reads an unsigned integer token with bounded length."
  @spec unsigned(binary()) :: {:ok, non_neg_integer(), binary()} | :error
  def unsigned(data) do
    with {:ok, t, rest} <- token(data),
         true <- byte_size(t) <= 20,
         {n, ""} when n >= 0 <- Integer.parse(t) do
      {:ok, n, rest}
    else
      _ -> :error
    end
  end

  defp parse(data, budget, depth) when budget > 0 and depth < @depth,
    do: direct(skip(data), budget - 1, depth)

  defp parse(_, _, _), do: :error

  defp direct(<<"<<", rest::binary>>, budget, depth), do: dictionary(rest, budget, depth + 1, %{})
  defp direct(<<?[, rest::binary>>, budget, depth), do: array(rest, budget, depth + 1, [])

  defp direct(<<?/, rest::binary>>, budget, _) do
    with {:ok, name, tail} <- word(rest, 0), do: {:ok, {:name, decode_name(name)}, tail, budget}
  end

  defp direct(<<?(, rest::binary>>, budget, _) do
    case literal(rest, 1, [], 0) do
      {:ok, value, tail} -> {:ok, value, tail, budget}
      _ -> :error
    end
  end

  defp direct(<<?<, rest::binary>>, budget, _) do
    case hex(rest, [], 0, nil) do
      {:ok, value, tail} -> {:ok, value, tail, budget}
      _ -> :error
    end
  end

  defp direct(data, budget, _) do
    with {:ok, t, rest} <- token(data), do: atom_value(t, rest, budget)
  end

  defp dictionary(data, budget, depth, acc) do
    case skip(data) do
      <<">>", rest::binary>> ->
        {:ok, acc, rest, budget}

      <<?/, rest::binary>> when budget > 0 ->
        with {:ok, name, tail} <- word(rest, 0),
             {:ok, value, remaining, left} <- parse(tail, budget - 1, depth) do
          dictionary(remaining, left, depth, Map.put(acc, decode_name(name), value))
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp array(data, budget, depth, acc) do
    case skip(data) do
      <<?], rest::binary>> ->
        {:ok, Enum.reverse(acc), rest, budget}

      tail ->
        case parse(tail, budget, depth) do
          {:ok, v, rest, left} -> array(rest, left, depth, [v | acc])
          _ -> :error
        end
    end
  end

  defp atom_value("true", rest, budget), do: {:ok, true, rest, budget}
  defp atom_value("false", rest, budget), do: {:ok, false, rest, budget}
  defp atom_value("null", rest, budget), do: {:ok, nil, rest, budget}

  defp atom_value(token, rest, budget) when byte_size(token) <= 32 do
    case Integer.parse(token) do
      {n, ""} when n >= 0 -> reference_or_number(n, rest, budget)
      {n, ""} -> {:ok, n, rest, budget}
      _ -> decimal(token, rest, budget)
    end
  end

  defp atom_value(_, _, _), do: :error

  defp reference_or_number(n, rest, budget) do
    with {:ok, g, tail} <- unsigned(rest),
         true <- g <= 65_535,
         {:ok, "R", remaining} <- token(tail) do
      {:ok, {:ref, n, g}, remaining, budget}
    else
      _ -> {:ok, n, rest, budget}
    end
  end

  defp decimal(token, rest, budget) do
    # PDF permits a leading decimal point but not scientific notation.
    if Regex.match?(~r/^[+-]?(?:[0-9]+\.[0-9]*|\.[0-9]+)$/, token) do
      normalized = normalize_decimal(token)

      case Float.parse(normalized) do
        {n, ""} -> {:ok, n, rest, budget}
        _ -> :error
      end
    else
      :error
    end
  end

  defp normalize_decimal(<<".", rest::binary>>), do: "0." <> rest

  defp normalize_decimal(<<sign, ".", rest::binary>>) when sign in [?+, ?-],
    do: <<sign, "0.", rest::binary>>

  defp normalize_decimal(t), do: if(String.ends_with?(t, "."), do: t <> "0", else: t)

  defp decode_name(name), do: decode_name(name, [])

  defp decode_name(<<?#, a, b, rest::binary>>, acc) do
    case {digit(a), digit(b)} do
      {x, y} when is_integer(x) and is_integer(y) -> decode_name(rest, [x * 16 + y | acc])
      _ -> decode_name(<<a, b, rest::binary>>, [?# | acc])
    end
  end

  defp decode_name(<<c, rest::binary>>, acc), do: decode_name(rest, [c | acc])
  defp decode_name(<<>>, acc), do: acc |> Enum.reverse() |> :erlang.list_to_binary()

  defp literal(<<?), rest::binary>>, 1, acc, size), do: {:ok, string_result(acc, size), rest}

  defp literal(<<?), rest::binary>>, depth, acc, size),
    do: literal_byte(rest, depth - 1, acc, size, ?))

  defp literal(<<?(, rest::binary>>, depth, acc, size) when depth < @depth,
    do: literal_byte(rest, depth + 1, acc, size, ?()

  defp literal(<<?(, _::binary>>, _, _, _), do: :error
  defp literal(<<?\\, rest::binary>>, depth, acc, size), do: escape(rest, depth, acc, size)

  defp literal(<<"\r\n", rest::binary>>, depth, acc, size),
    do: literal_byte(rest, depth, acc, size, 10)

  defp literal(<<"\r", rest::binary>>, depth, acc, size),
    do: literal_byte(rest, depth, acc, size, 10)

  defp literal(<<c, rest::binary>>, depth, acc, size), do: literal_byte(rest, depth, acc, size, c)
  defp literal(<<>>, _, _, _), do: :error

  defp literal_byte(rest, depth, acc, size, c),
    do: literal(rest, depth, if(size < @text_limit, do: [c | acc], else: acc), size + 1)

  defp escape(<<"\r\n", rest::binary>>, depth, acc, size), do: literal(rest, depth, acc, size)

  defp escape(<<c, rest::binary>>, depth, acc, size) when c in [10, 13],
    do: literal(rest, depth, acc, size)

  defp escape(<<a, b, c, rest::binary>>, depth, acc, size)
       when a in ?0..?7 and b in ?0..?7 and c in ?0..?7,
       do: literal_byte(rest, depth, acc, size, rem((a - 48) * 64 + (b - 48) * 8 + c - 48, 256))

  defp escape(<<a, b, rest::binary>>, depth, acc, size) when a in ?0..?7 and b in ?0..?7,
    do: literal_byte(rest, depth, acc, size, (a - 48) * 8 + b - 48)

  defp escape(<<a, rest::binary>>, depth, acc, size) when a in ?0..?7,
    do: literal_byte(rest, depth, acc, size, a - 48)

  defp escape(<<c, rest::binary>>, depth, acc, size),
    do:
      literal_byte(
        rest,
        depth,
        acc,
        size,
        Map.get(%{?n => 10, ?r => 13, ?t => 9, ?b => 8, ?f => 12}, c, c)
      )

  defp escape(_, _, _, _), do: :error

  defp hex(<<?>, rest::binary>>, acc, size, nil), do: {:ok, string_result(acc, size), rest}

  defp hex(<<?>, rest::binary>>, acc, size, n),
    do:
      {:ok, string_result(if(size < @text_limit, do: [n * 16 | acc], else: acc), size + 1), rest}

  defp hex(<<c, rest::binary>>, acc, size, pending) when c in @whitespace,
    do: hex(rest, acc, size, pending)

  defp hex(<<c, rest::binary>>, acc, size, pending) do
    case digit(c) do
      n when is_integer(n) and is_nil(pending) ->
        hex(rest, acc, size, n)

      n when is_integer(n) ->
        hex(rest, if(size < @text_limit, do: [pending * 16 + n | acc], else: acc), size + 1, nil)

      _ ->
        :error
    end
  end

  defp hex(_, _, _, _), do: :error

  defp string_result(acc, size) when size <= @text_limit,
    do: {:string, acc |> Enum.reverse() |> :erlang.list_to_binary()}

  defp string_result(_, size), do: {:omitted_string, size}

  defp digit(c) when c in ?0..?9, do: c - ?0
  defp digit(c) when c in ?a..?f, do: c - ?a + 10
  defp digit(c) when c in ?A..?F, do: c - ?A + 10
  defp digit(_), do: nil
end
