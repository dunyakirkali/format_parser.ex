defmodule FormatParser.Metadata.Opaque do
  @moduledoc false

  @doc "Retains bounded copied bytes, original size and whether all bytes were retained."
  @spec raw(binary(), non_neg_integer()) :: map()
  def raw(data, limit) do
    {size, prefix} = capture(data, limit)
    %{data: prefix, data_size: size, data_complete: byte_size(prefix) == size}
  end

  @doc "Retains original size and a bounded copied prefix without interpreting the bytes."
  @spec prefix(binary(), non_neg_integer()) :: map()
  def prefix(data, limit \\ 4096) do
    {size, prefix} = capture(data, limit)
    %{size: size, prefix: prefix}
  end

  defp capture(data, limit) do
    size = byte_size(data)
    {size, :binary.copy(binary_part(data, 0, min(size, limit)))}
  end
end
