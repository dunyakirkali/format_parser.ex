defmodule FormatParser.Video.ASFBinary do
  @moduledoc "Bounded ASF metadata field decoding helpers."

  @doc "Decodes a complete bounded UTF-16LE string, removing trailing NULs."
  @spec text(binary()) :: String.t() | nil
  def text(bytes) when byte_size(bytes) <= 8192 and rem(byte_size(bytes), 2) == 0 do
    case :unicode.characters_to_binary(bytes, {:utf16, :little}, :utf8) do
      value when is_binary(value) -> String.trim_trailing(value, <<0>>)
      _ -> nil
    end
  end

  def text(_), do: nil

  @doc "Retains the size and copied prefix of an opaque metadata field."
  @spec raw(binary()) :: map()
  def raw(data),
    do: %{
      size: byte_size(data),
      prefix: :binary.copy(binary_part(data, 0, min(4096, byte_size(data))))
    }

  @doc "Slices a complete field, never reading past the enclosing structure."
  @spec take(binary(), non_neg_integer()) :: {:ok, binary(), binary()} | :error
  def take(data, size) when size <= byte_size(data) do
    <<value::binary-size(^size), rest::binary>> = data
    {:ok, value, rest}
  end

  def take(_, _), do: :error

  @doc "Reads a counted list of variable-length metadata records with a 256-entry limit."
  @spec records(binary(), non_neg_integer(), (binary() -> {:ok, term(), binary()} | :error)) ::
          {map(), binary()}
  def records(data, count, decoder), do: records(data, count, decoder, 256, [], count)

  defp records(data, 0, _, _, acc, count),
    do: {%{declared_count: count, records: Enum.reverse(acc), complete: true}, data}

  defp records(data, _, _, 0, acc, count),
    do: {%{declared_count: count, records: Enum.reverse(acc), complete: false}, data}

  defp records(data, remaining, decoder, limit, acc, count) do
    case decoder.(data) do
      {:ok, value, rest} when byte_size(rest) < byte_size(data) ->
        records(rest, remaining - 1, decoder, limit - 1, [value | acc], count)

      _ ->
        {%{declared_count: count, records: Enum.reverse(acc), complete: false}, data}
    end
  end
end
