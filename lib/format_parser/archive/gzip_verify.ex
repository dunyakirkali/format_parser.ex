defmodule FormatParser.Archive.GzipVerify do
  @moduledoc "Bounded streaming CRC32 verification of an already located raw Deflate member."
  @max_size 16 * 1024 * 1024

  @doc "Verifies exact output size and computes CRC32, discarding each output batch."
  @spec checksum(binary(), non_neg_integer()) :: {:ok, non_neg_integer()} | :error
  def checksum(compressed, size)
      when size >= 0 and size <= @max_size and byte_size(compressed) <= 64 * 1024 * 1024 do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, -15, :error)

      with {:ok, crc} <- batches(z, compressed, 0, 0, size),
           :ok <- :zlib.inflateEnd(z) do
        {:ok, crc}
      else
        _ -> :error
      end
    catch
      _, _ -> :error
    after
      :zlib.close(z)
    end
  end

  def checksum(_, _), do: :error

  defp batches(z, input, total, crc, limit) do
    case :zlib.safeInflate(z, input) do
      {status, chunk} when status in [:continue, :finished] ->
        size = total + IO.iodata_length(chunk)
        process_batch(z, input, status, chunk, size, total, crc, limit)

      _ ->
        :error
    end
  end

  defp process_batch(_, _, _, _, size, _, _, limit) when size > limit, do: :error

  defp process_batch(_, _, :finished, chunk, size, _, crc, limit) when size == limit,
    do: {:ok, :erlang.crc32(crc, chunk)}

  defp process_batch(_, _, :finished, _, _, _, _, _), do: :error
  defp process_batch(_, <<>>, :continue, _, size, size, _, _), do: :error

  defp process_batch(z, _, :continue, chunk, size, _, crc, limit),
    do: batches(z, <<>>, size, :erlang.crc32(crc, chunk), limit)
end
