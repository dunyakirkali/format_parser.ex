defmodule FormatParser.Font.CFFIndex do
  @moduledoc """
  Bounded CFF INDEX reader. Offsets are validated once and only requested
  objects are sliced; character strings and subroutines remain opaque.
  """
  alias FormatParser.Font.SFNT
  @max_count 65_535

  @doc "Reads a CFF1 (16-bit) or CFF2 (32-bit) count INDEX at a table-relative offset."
  @spec read(binary(), non_neg_integer(), 1 | 2) :: {:ok, map()} | :error
  def read(data, offset, version) do
    size = if version == 1, do: 2, else: 4

    case SFNT.slice(data, offset, size) do
      nil -> :error
      count -> entries(data, offset + size, :binary.decode_unsigned(count))
    end
  end

  defp entries(_, start, 0),
    do: {:ok, %{count: 0, finish: start, bytes: 0, starts: {}, base: start}}

  defp entries(data, start, count) when count <= @max_count do
    with <<width>> when width in 1..4 <- SFNT.slice(data, start, 1),
         bytes when is_binary(bytes) <- SFNT.slice(data, start + 1, (count + 1) * width),
         [1 | _] = offsets <- for(<<n::size(width * 8) <- bytes>>, do: n),
         true <- Enum.all?(Enum.zip(offsets, tl(offsets)), fn {a, b} -> a <= b end),
         base = start + 1 + byte_size(bytes),
         finish = base + List.last(offsets) - 1,
         true <- finish <= byte_size(data) do
      {:ok,
       %{
         count: count,
         finish: finish,
         bytes: finish - base,
         starts: List.to_tuple(offsets),
         base: base
       }}
    else
      _ -> :error
    end
  end

  defp entries(_, _, _), do: :error

  @doc "Returns an object slice if both the index and per-object size are valid."
  @spec object(binary(), map(), non_neg_integer(), pos_integer()) :: binary() | nil
  def object(data, %{count: count} = index, n, limit) when n >= 0 and n < count do
    start = elem(index.starts, n)
    size = elem(index.starts, n + 1) - start
    if size <= limit, do: SFNT.slice(data, index.base + start - 1, size)
  end

  def object(_, _, _, _), do: nil

  @doc "Returns only INDEX count, offsets and encoded bytes, never payloads."
  @spec summary(map()) :: map()
  def summary(index), do: Map.take(index, [:count, :finish, :bytes])
end
