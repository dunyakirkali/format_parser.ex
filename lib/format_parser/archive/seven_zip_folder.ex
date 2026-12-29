defmodule FormatParser.Archive.SevenZipFolder do
  @moduledoc "Reads bounded 7z coder and stream-binding descriptors; executes no coder."
  import Bitwise
  import FormatParser.Archive.SevenZipFields

  @doc "Parses a bounded folder graph."
  @spec parse(binary()) :: {:ok, map(), binary()} | :error
  def parse(bytes) do
    with {:ok, count, rest} when count > 0 <- limited(bytes, 16),
         {:ok, coders, rest} <- vector(rest, count, &coder/1),
         inputs = Enum.sum(Enum.map(coders, & &1.input_streams)),
         outputs = Enum.sum(Enum.map(coders, & &1.output_streams)),
         true <- inputs <= 32 and outputs <= 32 and inputs >= outputs,
         {:ok, binds, rest} <- vector(rest, outputs - 1, &bind_pair/1),
         {:ok, packed, final, tail} <- graph(binds, inputs, outputs, rest) do
      {:ok,
       %{
         coders: coders,
         input_streams: inputs,
         output_streams: outputs,
         bindings: binds,
         packed_indices: packed,
         final_output_index: final,
         encrypted: Enum.any?(coders, &(&1.method == :aes256))
       }, tail}
    else
      _ -> :error
    end
  end

  defp coder(<<flags, rest::binary>>) when band(flags, 0xC0) == 0 do
    with id_size when id_size in 1..8 <- band(flags, 15),
         {:ok, id, rest} <- take(rest, id_size),
         {:ok, inputs, outputs, rest} <- streams(rest, flags),
         {:ok, props, tail} <- props(rest, flags) do
      method = method(id)

      {:ok,
       %{
         id: Base.encode16(id, case: :lower),
         method: method,
         input_streams: inputs,
         output_streams: outputs,
         properties_size: byte_size(props),
         properties: if(method in [:lzma, :lzma2], do: :binary.copy(props)),
         dictionary_size: dictionary(method, props)
       }, tail}
    else
      _ -> :error
    end
  end

  defp coder(_), do: :error
  defp streams(rest, flags) when band(flags, 16) == 0, do: {:ok, 1, 1, rest}

  defp streams(bytes, _) do
    with {:ok, inputs, rest} when inputs > 0 <- limited(bytes, 32),
         {:ok, outputs, tail} when outputs > 0 <- limited(rest, 32) do
      {:ok, inputs, outputs, tail}
    else
      _ -> :error
    end
  end

  defp props(bytes, flags) when band(flags, 32) != 0, do: bytes(bytes, 4096)
  defp props(bytes, _), do: {:ok, <<>>, bytes}

  defp bind_pair(bytes) do
    with {:ok, input, rest} <- uint(bytes),
         {:ok, output, tail} <- uint(rest),
         do: {:ok, %{input: input, output: output}, tail}
  end

  defp graph(binds, inputs, outputs, bytes) do
    bound_inputs = Enum.map(binds, & &1.input)
    bound_outputs = Enum.map(binds, & &1.output)

    with true <- valid_indices?(bound_inputs, inputs) and valid_indices?(bound_outputs, outputs),
         packed = Enum.to_list(0..(inputs - 1)) -- bound_inputs,
         [final] <- Enum.to_list(0..(outputs - 1)) -- bound_outputs,
         {:ok, packed, rest} <- packed_indices(bytes, packed) do
      {:ok, packed, final, rest}
    else
      _ -> :error
    end
  end

  defp valid_indices?(indices, limit),
    do: length(indices) == length(Enum.uniq(indices)) and Enum.all?(indices, &(&1 < limit))

  defp packed_indices(bytes, [_] = packed), do: {:ok, packed, bytes}

  defp packed_indices(bytes, packed) do
    with {:ok, actual, rest} <- vector(bytes, length(packed), &uint/1),
         true <- Enum.sort(actual) == Enum.sort(packed) do
      {:ok, actual, rest}
    else
      _ -> :error
    end
  end

  defp method(id) do
    Map.get(
      %{
        <<0>> => :copy,
        <<3>> => :delta,
        <<4>> => :bcj,
        <<5>> => :ppc,
        <<6>> => :ia64,
        <<7>> => :arm,
        <<8>> => :arm_thumb,
        <<9>> => :sparc,
        <<10>> => :arm64,
        <<11>> => :riscv,
        <<0x21>> => :lzma2,
        <<3, 1, 1>> => :lzma,
        <<3, 3, 1, 3>> => :bcj,
        <<3, 3, 1, 0x1B>> => :bcj2,
        <<3, 4, 1>> => :ppmd,
        <<4, 1, 8>> => :deflate,
        <<4, 1, 9>> => :deflate64,
        <<4, 2, 2>> => :bzip2,
        <<6, 0xF1, 7, 1>> => :aes256,
        <<2, 3, 2>> => :swap2,
        <<2, 3, 4>> => :swap4
      },
      id,
      :unknown
    )
  end

  defp dictionary(:lzma, <<_, size::little-32>>), do: size
  defp dictionary(:lzma2, <<40>>), do: 0xFFFFFFFF
  defp dictionary(:lzma2, <<prop>>) when prop < 40, do: bsl(2 + band(prop, 1), div(prop, 2) + 11)
  defp dictionary(_, _), do: nil
end
