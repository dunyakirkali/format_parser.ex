defmodule FormatParser.Image.XCFBinary do
  @moduledoc false

  @doc "Reads an XCF string (including its NUL terminator) without assuming valid UTF-8."
  @spec string(binary()) :: {:ok, binary(), binary()} | :error
  def string(<<0::32, rest::binary>>), do: {:ok, "", rest}

  def string(<<size::32, value::binary-size(size), rest::binary>>)
      when size <= 65_536 and size > 0 do
    case value do
      <<name::binary-size(size - 1), 0>> -> {:ok, name, rest}
      _ -> :error
    end
  end

  def string(_), do: :error

  @doc "Reads a version-dependent absolute pointer."
  @spec pointer(binary(), 32 | 64) :: {:ok, non_neg_integer(), binary()} | :error
  def pointer(<<n::32, rest::binary>>, 32), do: {:ok, n, rest}
  def pointer(<<n::64, rest::binary>>, 64), do: {:ok, n, rest}
  def pointer(_, _), do: :error

  @doc "Reads a bounded zero-terminated pointer directory."
  @spec pointers(binary(), 32 | 64, non_neg_integer()) ::
          {:ok, list(non_neg_integer()), binary()} | {:error, list(non_neg_integer())}
  def pointers(data, bits, limit), do: pointers(data, bits, limit, [])

  defp pointers(data, bits, limit, acc) do
    case pointer(data, bits) do
      {:ok, 0, rest} -> {:ok, Enum.reverse(acc), rest}
      {:ok, n, rest} when limit > 0 -> pointers(rest, bits, limit - 1, [n | acc])
      _ -> {:error, Enum.reverse(acc)}
    end
  end

  @doc "Reads an IEEE float, retaining the raw bits of nonfinite values."
  @spec float(binary()) :: float() | {:non_finite, non_neg_integer()}
  def float(<<value::float-32>>), do: value
  def float(<<bits::32>>), do: {:non_finite, bits}

  @doc "Reads a length-prefixed blob, capped by the caller's containing record."
  @spec blob(binary()) :: {:ok, binary(), binary()} | :error
  def blob(<<size::32, data::binary-size(size), rest::binary>>), do: {:ok, data, rest}
  def blob(_), do: :error

  @doc "Maps a numbered enum to a known name or preserves an unknown code."
  @spec enum(list(atom()), integer()) :: atom() | {:unknown, integer()}
  def enum(values, code) when code >= 0, do: Enum.at(values, code, {:unknown, code})
  def enum(_, code), do: {:unknown, code}

  @doc "Reads a bounded list of variable-length records."
  @spec repeat(binary(), non_neg_integer(), (binary() -> {:ok, term(), binary()} | :error)) ::
          {:ok, list(), binary()} | :error
  def repeat(data, count, reader) when count <= 4096, do: repeat(data, count, reader, [])
  def repeat(_, _, _), do: :error
  defp repeat(data, 0, _, acc), do: {:ok, Enum.reverse(acc), data}

  defp repeat(data, count, reader, acc) do
    case reader.(data) do
      {:ok, value, rest} -> repeat(rest, count - 1, reader, [value | acc])
      _ -> :error
    end
  end
end
