defmodule FormatParser.BoundedInflate do
  @moduledoc false

  @doc "Collects bounded zlib output using OTP's default stream-boundary behavior."
  @spec inflate(binary(), :zlib | :gzip | :raw, non_neg_integer()) ::
          {:ok, binary()} | {:error, :output_limit | :invalid_stream}
  def inflate(data, wrapper, limit) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, window_bits(wrapper))
      result = batches(z, data, [], 0, limit)
      if match?({:ok, _}, result), do: :zlib.inflateEnd(z)
      result
    catch
      _, _ -> {:error, :invalid_stream}
    after
      :zlib.close(z)
    end
  end

  defp window_bits(:zlib), do: 15
  defp window_bits(:gzip), do: 31
  defp window_bits(:raw), do: -15

  defp batches(z, input, acc, total, limit) do
    case :zlib.safeInflate(z, input) do
      {status, chunk} when status in [:continue, :finished] ->
        size = total + IO.iodata_length(chunk)

        cond do
          size > limit -> {:error, :output_limit}
          status == :finished -> {:ok, IO.iodata_to_binary(Enum.reverse([chunk | acc]))}
          size == total and input == <<>> -> {:error, :invalid_stream}
          true -> batches(z, <<>>, [chunk | acc], size, limit)
        end

      _ ->
        {:error, :invalid_stream}
    end
  end
end
