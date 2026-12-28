defmodule FormatParser.Document.RTFLexer do
  @moduledoc """
  Bounded, single-pass RTF token scanner. Binary runs are consumed by byte
  length without interpreting braces or exposing their contents.
  """
  @max_bytes 32 * 1024 * 1024
  @max_tokens 1_000_000
  @max_depth 128
  @breaks ["{", "}", "\\", "\r", "\n"]

  @doc "Reduces RTF tokens, returning accumulated metadata and any lexical warning."
  @spec reduce(binary(), term(), (term(), term() -> term())) :: {term(), atom() | nil}
  def reduce(file, acc, reducer) do
    size = min(byte_size(file), @max_bytes)
    {acc, error} = walk(binary_part(file, 0, size), acc, reducer, 0, 0)
    {acc, if(size < byte_size(file), do: :rtf_byte_limit, else: error)}
  end

  defp walk(_, acc, _, n, _) when n >= @max_tokens, do: {acc, :rtf_token_limit}
  defp walk(<<>>, acc, _, _, 0), do: {acc, nil}
  defp walk(<<>>, acc, _, _, _), do: {acc, :truncated_rtf_group}

  defp walk(<<"{", rest::binary>>, acc, fun, n, depth) when depth < @max_depth,
    do: walk(rest, fun.(:open, acc), fun, n + 1, depth + 1)

  defp walk(<<"{", _::binary>>, acc, _, _, _), do: {acc, :rtf_depth_limit}

  defp walk(<<"}", rest::binary>>, acc, fun, _n, 1),
    do: {fun.(:close, acc), if(trailing?(rest), do: nil, else: :trailing_rtf_data)}

  defp walk(<<"}", rest::binary>>, acc, fun, n, depth) when depth > 1,
    do: walk(rest, fun.(:close, acc), fun, n + 1, depth - 1)

  defp walk(<<"}", _::binary>>, acc, _, _, _), do: {acc, :unbalanced_rtf_group}

  defp walk(<<c, rest::binary>>, acc, fun, n, depth) when c in [10, 13],
    do: walk(rest, acc, fun, n + 1, depth)

  defp walk(<<"\\", rest::binary>>, acc, fun, n, depth),
    do: control(rest, acc, fun, n, depth)

  defp walk(data, acc, fun, n, depth) do
    {text, rest} = text(data)
    walk(rest, fun.({:text, text}, acc), fun, n + 1, depth)
  end

  defp trailing?(<<>>), do: true
  defp trailing?(<<c, rest::binary>>) when c in [9, 10, 13, 32], do: trailing?(rest)
  defp trailing?(_), do: false

  defp text(data) do
    case :binary.match(data, @breaks) do
      {i, _} -> :erlang.split_binary(data, i)
      :nomatch -> {data, <<>>}
    end
  end

  defp control(<<"'", a, b, rest::binary>>, acc, fun, n, depth) do
    with {x, ""} <- Integer.parse(<<a, b>>, 16),
         true <- x in 0..255,
         true <- hex?(a) and hex?(b) do
      walk(rest, fun.({:text, <<x>>}, acc), fun, n + 1, depth)
    else
      _ -> {acc, :invalid_rtf_hex}
    end
  end

  defp control(<<"'", _::binary>>, acc, _, _, _), do: {acc, :truncated_rtf_hex}
  defp control(<<>>, acc, _, _, _), do: {acc, :truncated_rtf_control}

  defp control(<<c, _::binary>> = data, acc, fun, n, depth)
       when c in ?a..?z or c in ?A..?Z do
    with {:ok, name, tail} <- word(data, 0),
         {:ok, param, tail} <- parameter(tail) do
      dispatch(name, param, delimiter(tail), acc, fun, n, depth)
    else
      _ -> {acc, :rtf_control_limit}
    end
  end

  defp control(<<"\r\n", rest::binary>>, acc, fun, n, depth),
    do: walk(rest, fun.({:symbol, 10}, acc), fun, n + 1, depth)

  defp control(<<symbol, rest::binary>>, acc, fun, n, depth),
    do: walk(rest, fun.({:symbol, symbol}, acc), fun, n + 1, depth)

  defp dispatch("bin", count, rest, acc, fun, n, depth)
       when is_integer(count) and count >= 0 and count <= byte_size(rest) do
    <<_::binary-size(count), tail::binary>> = rest
    walk(tail, fun.({:binary, count}, acc), fun, n + 1, depth)
  end

  defp dispatch("bin", _, _, acc, _, _, _), do: {acc, :invalid_or_truncated_rtf_binary}

  defp dispatch(name, param, rest, acc, fun, n, depth),
    do: walk(rest, fun.({:word, name, param}, acc), fun, n + 1, depth)

  defp word(data, n) do
    case data do
      <<c, rest::binary>> when (c in ?a..?z or c in ?A..?Z) and n < 64 ->
        case word(rest, n + 1) do
          {:ok, name, tail} -> {:ok, <<c, name::binary>>, tail}
          _ -> :error
        end

      <<c, _::binary>> when c in ?a..?z or c in ?A..?Z ->
        :error

      _ ->
        {:ok, <<>>, data}
    end
  end

  defp parameter(<<"-", c, rest::binary>>) when c in ?0..?9,
    do: digits(<<c, rest::binary>>, 0, 0, -1)

  defp parameter(<<c, _::binary>> = data) when c in ?0..?9,
    do: digits(data, 0, 0, 1)

  defp parameter(data), do: {:ok, nil, data}

  defp digits(<<c, rest::binary>>, n, value, sign) when c in ?0..?9 and n < 10,
    do: digits(rest, n + 1, value * 10 + c - ?0, sign)

  defp digits(<<c, _::binary>>, _, _, _) when c in ?0..?9, do: :error
  defp digits(rest, _, value, sign), do: {:ok, value * sign, rest}

  defp delimiter(<<" ", rest::binary>>), do: rest
  defp delimiter(rest), do: rest

  defp hex?(c), do: c in ?0..?9 or c in ?a..?f or c in ?A..?F
end
