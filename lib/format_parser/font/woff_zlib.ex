defmodule FormatParser.Font.WOFFZlib do
  @moduledoc """
  Strict bounded zlib decoding for independently compressed WOFF blocks.
  Rejects truncated, trailing and concatenated streams, excess output and
  declared-length mismatches; no external decompressor is needed.
  """

  @doc "Decodes a single zlib stream to exactly the declared bounded length."
  @spec inflate(binary(), non_neg_integer()) :: {:ok, binary()} | :error
  def inflate(data, size)
      when size in 0..(8 * 1024 * 1024) and byte_size(data) <= 8 * 1024 * 1024 do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 15, :error)

      with {:ok, decoded} <- batches(z, data, [], 0, size),
           :ok <- :zlib.inflateEnd(z) do
        {:ok, decoded}
      else
        _ -> :error
      end
    catch
      _, _ -> :error
    after
      :zlib.close(z)
    end
  end

  def inflate(_, _), do: :error

  defp batches(z, data, acc, count, limit) do
    {status, out} = :zlib.safeInflate(z, data)
    next = count + IO.iodata_length(out)

    cond do
      next > limit ->
        :error

      status == :finished and next == limit ->
        {:ok, IO.iodata_to_binary(Enum.reverse([out | acc]))}

      status == :finished ->
        :error

      next == count and data == <<>> ->
        :error

      true ->
        batches(z, <<>>, [out | acc], next, limit)
    end
  end
end
