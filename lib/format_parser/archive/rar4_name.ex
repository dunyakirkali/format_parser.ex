defmodule FormatParser.Archive.RAR4Name do
  @moduledoc "Bounded legacy RAR Unicode delta-name decoder."
  import Bitwise
  alias FormatParser.Archive.RARFields

  @doc "Returns a legacy name and its encoding descriptor."
  @spec decode(binary(), boolean()) :: {binary(), atom()}
  def decode(bytes, false), do: {RARFields.text(bytes), :legacy}

  def decode(bytes, true) do
    case :binary.split(bytes, <<0>>) do
      [name] -> {RARFields.text(name), if(String.valid?(name), do: :utf8, else: :legacy_fallback)}
      [legacy, <<high, encoded::binary>>] -> unicode(legacy, high, encoded)
      [legacy, _] -> {RARFields.text(legacy), :legacy_fallback}
    end
  end

  defp unicode(legacy, high, encoded) do
    with {:ok, units} <- run(encoded, legacy, high, 0, 0, 0, []),
         name when is_binary(name) <-
           :unicode.characters_to_binary(
             IO.iodata_to_binary(Enum.reverse(units)),
             {:utf16, :little},
             :utf8
           ) do
      {name, :rar_unicode}
    else
      _ -> {RARFields.text(legacy), :legacy_fallback}
    end
  end

  defp run(<<>>, _, _, _, _, _, acc), do: {:ok, acc}
  defp run(_, _, _, count, _, _, _) when count >= 4096, do: :error

  defp run(<<flags, rest::binary>>, legacy, high, count, _, 0, acc),
    do: run(rest, legacy, high, count, flags, 4, acc)

  defp run(bytes, legacy, high, count, flags, left, acc) do
    case operation(bsr(flags, 6), bytes, legacy, high, count) do
      {:ok, units, rest} ->
        run(
          rest,
          legacy,
          high,
          count + length(units),
          band(bsl(flags, 2), 255),
          left - 1,
          units ++ acc
        )

      _ ->
        :error
    end
  end

  defp operation(0, <<low, rest::binary>>, _, _, _), do: {:ok, [<<low, 0>>], rest}
  defp operation(1, <<low, rest::binary>>, _, high, _), do: {:ok, [<<low, high>>], rest}
  defp operation(2, <<unit::binary-size(2), rest::binary>>, _, _, _), do: {:ok, [unit], rest}

  defp operation(3, <<length, correction, rest::binary>>, legacy, high, count)
       when band(length, 128) != 0,
       do: copied(legacy, count, band(length, 127) + 2, correction, high, rest)

  defp operation(3, <<length, rest::binary>>, legacy, _, count) when length < 128,
    do: copied(legacy, count, length + 2, 0, 0, rest)

  defp operation(_, _, _, _, _), do: :error

  defp copied(legacy, offset, size, correction, high, rest)
       when offset + size <= byte_size(legacy) and offset + size <= 4096 do
    units =
      for <<low <- binary_part(legacy, offset, size)>>, do: <<band(low + correction, 255), high>>

    {:ok, Enum.reverse(units), rest}
  end

  defp copied(_, _, _, _, _, _), do: :error
end
