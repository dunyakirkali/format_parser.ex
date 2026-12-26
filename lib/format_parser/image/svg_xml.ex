defmodule FormatParser.Image.SVGXML do
  @moduledoc false

  @name ~r/\A[A-Za-z_:\x80-\xFF][A-Za-z0-9_.:\-\x80-\xFF]{0,255}/
  @entities %{"amp" => "&", "lt" => "<", "gt" => ">", "apos" => "'", "quot" => "\""}
  @entity ~r/&(#x[0-9a-fA-F]{1,6}|#[0-9]{1,7}|[A-Za-z_][A-Za-z0-9_.:-]{0,127});/
  @attribute_limit 256
  @value_limit 1024 * 1024

  @doc "Reads one XML lexical token without resolving DTDs or arbitrary entities."
  @spec next(binary()) :: tuple() | :error
  def next(<<>>), do: {:eof}
  def next(<<"<!--", data::binary>>), do: delimited(data, "-->", :comment)
  def next(<<"<![CDATA[", data::binary>>), do: delimited(data, "]]>", :cdata)
  def next(<<"<?", data::binary>>), do: delimited(data, "?>", :pi)

  def next(<<"<!DOCTYPE", data::binary>>) do
    case declaration(data, 0, nil, 0) do
      {:ok, length, rest} -> {:doctype, binary_part(data, 0, length), rest}
      _ -> :error
    end
  end

  def next(<<"</", data::binary>>) do
    with {:ok, name, rest} <- name(data),
         <<">", tail::binary>> <- trim(rest) do
      {:close, name, tail}
    else
      _ -> :error
    end
  end

  def next(<<"<!", _::binary>>), do: :error

  def next(<<"<", data::binary>>) do
    with {:ok, name, rest} <- name(data),
         {:ok, attrs, empty, tail} <- attributes(rest, [], %{}, @attribute_limit) do
      {:open, name, attrs, empty, tail}
    else
      _ -> :error
    end
  end

  def next(data) do
    case :binary.match(data, "<") do
      {size, 1} ->
        <<text::binary-size(size), rest::binary>> = data
        {:text, text, rest}

      :nomatch ->
        {:text, data, <<>>}
    end
  end

  @doc "Trims XML's four whitespace characters from the start."
  @spec trim(binary()) :: binary()
  def trim(<<c, rest::binary>>) when c in [9, 10, 13, 32], do: trim(rest)
  def trim(data), do: data

  @doc "Decodes only XML's built-in named entities and numeric character references."
  @spec entities(binary()) :: binary()
  def entities(data) do
    Regex.replace(@entity, data, fn original, name -> entity(name, original) end)
  end

  defp entity(<<"#x", digits::binary>>, original), do: codepoint(digits, 16, original)
  defp entity(<<"#", digits::binary>>, original), do: codepoint(digits, 10, original)
  defp entity(name, original), do: Map.get(@entities, name, original)

  defp codepoint(digits, base, original) do
    case Integer.parse(digits, base) do
      {n, ""}
      when n in [9, 10, 13] or n in 32..0xD7FF or n in 0xE000..0xFFFD or n in 0x10000..0x10FFFF ->
        <<n::utf8>>

      _ ->
        original
    end
  end

  defp name(data) do
    case Regex.run(@name, data) do
      [name] -> {:ok, name, binary_part(data, byte_size(name), byte_size(data) - byte_size(name))}
      _ -> :error
    end
  end

  defp attributes(data, acc, seen, left) do
    trimmed = trim(data)

    case trimmed do
      <<"/>", rest::binary>> ->
        {:ok, Enum.reverse(acc), true, rest}

      <<">", rest::binary>> ->
        {:ok, Enum.reverse(acc), false, rest}

      _ when left > 0 and byte_size(trimmed) < byte_size(data) ->
        attribute(trimmed, acc, seen, left)

      _ ->
        :error
    end
  end

  defp attribute(data, acc, seen, left) do
    with {:ok, name, rest} <- name(data),
         false <- Map.has_key?(seen, name),
         <<"=", rest::binary>> <- trim(rest),
         {:ok, value, rest} <- quoted(trim(rest)) do
      attributes(rest, [{name, entities(value)} | acc], Map.put(seen, name, true), left - 1)
    else
      _ -> :error
    end
  end

  defp quoted(<<q, data::binary>>) when q in [?", ?'] do
    case :binary.match(data, <<q>>, scope: {0, min(byte_size(data), @value_limit + 1)}) do
      {size, 1} ->
        <<value::binary-size(size), ^q, rest::binary>> = data
        if :binary.match(value, "<") == :nomatch, do: {:ok, value, rest}, else: :error

      _ ->
        :error
    end
  end

  defp quoted(_), do: :error

  defp delimited(data, delimiter, kind) do
    case :binary.match(data, delimiter) do
      {size, length} ->
        <<value::binary-size(size), _::binary-size(length), rest::binary>> = data
        {kind, value, rest}

      _ ->
        :error
    end
  end

  # Track quoted strings and internal-subset delimiters; skip comments inside
  # declarations, but never parse or expand anything declared by the DTD.
  defp declaration(_, _, _, count) when count > 65_536, do: :error
  defp declaration(<<>>, _, _, _), do: :error

  defp declaration(<<q, rest::binary>>, depth, q, count) when q in [?", ?'],
    do: declaration(rest, depth, nil, count + 1)

  defp declaration(<<_, rest::binary>>, depth, q, count) when q != nil,
    do: declaration(rest, depth, q, count + 1)

  defp declaration(<<"<!--", rest::binary>>, depth, nil, count) do
    case delimited(rest, "-->", :comment) do
      {:comment, value, tail} -> declaration(tail, depth, nil, count + byte_size(value) + 7)
      _ -> :error
    end
  end

  defp declaration(<<q, rest::binary>>, depth, nil, count) when q in [?", ?'],
    do: declaration(rest, depth, q, count + 1)

  defp declaration(<<"[", rest::binary>>, depth, nil, count),
    do: declaration(rest, depth + 1, nil, count + 1)

  defp declaration(<<"]", rest::binary>>, depth, nil, count) when depth > 0,
    do: declaration(rest, depth - 1, nil, count + 1)

  defp declaration(<<">", rest::binary>>, 0, nil, count), do: {:ok, count, rest}

  defp declaration(<<_, rest::binary>>, depth, nil, count),
    do: declaration(rest, depth, nil, count + 1)
end
