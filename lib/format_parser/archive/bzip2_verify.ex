defmodule FormatParser.Archive.Bzip2Verify do
  @moduledoc """
  Bounded reverse BWT and first-stage RLE for Bzip2 block size/CRC metadata.
  Original file data is never retained or returned. CRC updates use small
  bit-reversed batches to convert OTP's reflected CRC32 to CRC-32/BZIP2.
  """
  import Bitwise
  @max_block 900_000
  @max_crc_output 16 * 1024 * 1024
  @batch 16_384

  @reverse_bytes List.to_tuple(
                   for byte <- 0..255 do
                     Enum.reduce(0..7, 0, fn shift, acc ->
                       bor(bsl(acc, 1), band(bsr(byte, shift), 1))
                     end)
                   end
                 )

  @doc "Counts the original size and optionally checks the Bzip2 block CRC."
  @spec verify(binary(), non_neg_integer(), non_neg_integer()) :: {:ok, map()} | :error
  def verify(transformed, pointer, budget)
      when byte_size(transformed) in 1..@max_block and pointer >= 0 and
             pointer < byte_size(transformed) and budget in 0..@max_crc_output do
    permutation = permutation(transformed)
    state = %{last: nil, run: 0, size: 0, budget: budget, crc: 0, batch: <<>>}

    with {:ok, final} <-
           traverse(
             transformed,
             permutation,
             elem(permutation, pointer),
             byte_size(transformed),
             state
           ),
         {:ok, final} <- flush_run(final) do
      {:ok, %{uncompressed_size: final.size, crc32_computed: final_crc(final)}}
    end
  end

  def verify(_, _, _), do: :error

  # Stable grouping constructs the LF inverse index: F-row -> L-row.
  # At most 900,000 indices; no output-sized buffer or dictionary.
  defp permutation(bytes) do
    groups = group(bytes, 0, %{})

    0..255
    |> Enum.flat_map(&Enum.reverse(Map.get(groups, &1, [])))
    |> List.to_tuple()
  end

  defp group(<<>>, _, groups), do: groups

  defp group(<<byte, rest::binary>>, index, groups),
    do: group(rest, index + 1, Map.update(groups, byte, [index], &[index | &1]))

  defp traverse(_, _, _, 0, state), do: {:ok, state}

  defp traverse(bytes, permutation, pos, left, state) do
    value = :binary.at(bytes, pos)
    next = consume(state, value)
    traverse(bytes, permutation, elem(permutation, pos), left - 1, next)
  end

  # Four repeated bytes are followed by a run-count byte. That byte is
  # metadata of the compression algorithm, not another original byte.
  defp consume(%{run: 4, last: last} = state, value),
    do: %{emit(state, last, 4 + value) | last: nil, run: 0}

  defp consume(%{last: value, run: run} = state, value), do: %{state | run: run + 1}
  defp consume(%{last: nil} = state, value), do: %{state | last: value, run: 1}
  defp consume(state, value), do: %{emit(state, state.last, state.run) | last: value, run: 1}

  defp flush_run(%{run: 4}), do: :error
  defp flush_run(%{run: 0} = state), do: {:ok, state}
  defp flush_run(state), do: {:ok, emit(state, state.last, state.run)}

  defp emit(%{crc: nil} = state, _, count), do: %{state | size: state.size + count}

  defp emit(state, _, count) when state.size + count > state.budget,
    do: %{state | size: state.size + count, crc: nil, batch: <<>>}

  defp emit(state, byte, count) do
    reversed = elem(@reverse_bytes, byte)
    batch = state.batch <> :binary.copy(<<reversed>>, count)
    state = %{state | size: state.size + count, batch: batch}
    if byte_size(batch) >= @batch, do: flush_crc(state), else: state
  end

  defp flush_crc(state), do: %{state | crc: :erlang.crc32(state.crc, state.batch), batch: <<>>}
  defp final_crc(%{crc: nil}), do: nil

  defp final_crc(state) do
    %{crc: crc} = flush_crc(state)
    reverse_crc(crc, 0, 0)
  end

  defp reverse_crc(_, 4, acc), do: acc

  defp reverse_crc(crc, count, acc) do
    byte = elem(@reverse_bytes, band(crc, 255))
    reverse_crc(bsr(crc, 8), count + 1, bor(bsl(acc, 8), byte))
  end
end
