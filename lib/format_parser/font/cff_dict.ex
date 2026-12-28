defmodule FormatParser.Font.CFFDict do
  @moduledoc """
  CFF DICT operand decoder with strict byte, operation and stack ceilings.
  Decodes lexical operands and operator descriptors, never CharStrings,
  PostScript payloads or blended variations.
  """
  @max_bytes 65_536
  @max_operations 4096
  @max_operands 513

  @doc "Reads an inert numeric DICT; CFF2 blended values are omitted."
  @spec parse(binary() | nil, 1 | 2) :: {:ok, map()} | :error
  def parse(data, version) when is_binary(data) and byte_size(data) <= @max_bytes,
    do: scan(data, version, [], 0, %{}, @max_operations, false)

  def parse(_, _), do: :error

  defp scan(<<>>, _, [], _, values, _, _), do: {:ok, values}
  defp scan(_, _, _, _, _, 0, _), do: :error

  defp scan(data, version, stack, count, values, budget, blended) do
    case token(data) do
      {:number, value, rest} when count < @max_operands ->
        scan(rest, version, [value | stack], count + 1, values, budget - 1, blended)

      {:operator, 23, rest} when version == 2 ->
        scan(rest, version, [], 0, values, budget - 1, true)

      {:operator, operator, rest} ->
        next = if blended, do: values, else: Map.put(values, operator, Enum.reverse(stack))
        scan(rest, version, [], 0, next, budget - 1, false)

      _ ->
        :error
    end
  end

  defp token(<<28, n::signed-16, rest::binary>>), do: {:number, n, rest}
  defp token(<<29, n::signed-32, rest::binary>>), do: {:number, n, rest}
  defp token(<<30, rest::binary>>), do: real(rest, "", 64)
  defp token(<<n, rest::binary>>) when n in 32..246, do: {:number, n - 139, rest}

  defp token(<<n, b, rest::binary>>) when n in 247..250,
    do: {:number, (n - 247) * 256 + b + 108, rest}

  defp token(<<n, b, rest::binary>>) when n in 251..254,
    do: {:number, -(n - 251) * 256 - b - 108, rest}

  defp token(<<12, n, rest::binary>>), do: {:operator, {12, n}, rest}
  defp token(<<n, rest::binary>>) when n in 0..27 and n != 12, do: {:operator, n, rest}
  defp token(_), do: :error

  defp real(_, _, 0), do: :error

  defp real(<<hi::4, lo::4, rest::binary>>, text, limit) do
    case nibble(hi, text) do
      {:done, result} -> {:number, result, rest}
      {:more, text} -> real_low(lo, rest, text, limit)
      :error -> :error
    end
  end

  defp real(_, _, _), do: :error

  defp real_low(lo, rest, text, limit) do
    case nibble(lo, text) do
      {:done, result} -> {:number, result, rest}
      {:more, text} -> real(rest, text, limit - 1)
      :error -> :error
    end
  end

  defp nibble(n, text) when n in 0..9, do: {:more, text <> Integer.to_string(n)}
  defp nibble(10, text), do: {:more, text <> "."}
  defp nibble(11, text), do: {:more, text <> "E"}
  defp nibble(12, text), do: {:more, text <> "E-"}
  defp nibble(14, text), do: {:more, text <> "-"}
  defp nibble(15, text), do: number(text)
  defp nibble(_, _), do: :error

  defp number(text) do
    text = normalize_decimal(text)

    case Float.parse(text) do
      {value, ""} -> {:done, value}
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp normalize_decimal("." <> rest), do: "0." <> rest
  defp normalize_decimal("-." <> rest), do: "-0." <> rest
  defp normalize_decimal(text), do: text
end
