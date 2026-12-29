defmodule FormatParser.Archive.XZVerify do
  @moduledoc """
  Bounded XZ block integrity verification using the shared raw LZMA2 decoder.

  Supports single LZMA2 and length-preserving Delta + LZMA2 filter chains.
  Unsupported filters/checks are explicitly opaque. Verification never returns
  or writes decoded file content; only the declared-check comparison and size
  validation are exposed.
  """

  import Bitwise

  alias FormatParser.Archive.SevenZipLZMA

  @max_output 512 * 1024
  @max_input 2 * 1024 * 1024
  @crc64_mask 0xFFFFFFFFFFFFFFFF
  @crc64_poly 0xC96C5795D7870F42
  @crc64_table List.to_tuple(
                 for byte <- 0..255 do
                   Enum.reduce(1..8, byte, fn _, acc ->
                     if band(acc, 1) == 1, do: bxor(acc >>> 1, @crc64_poly), else: acc >>> 1
                   end)
                 end
               )

  @doc "Verifies a bounded block and returns inert integrity and size descriptors."
  @spec verify(binary(), non_neg_integer(), list(), atom() | non_neg_integer(), binary()) :: map()
  def verify(compressed, size, filters, check_type, declared_check)
      when is_binary(compressed) and is_integer(size) and size >= 0 and is_list(filters) and
             is_binary(declared_check) do
    with :ok <- input_budget(compressed, size),
         {:ok, check} <- check_kind(check_type),
         :ok <- check_length(check, declared_check),
         {:ok, properties, reverse_filters} <- filter_chain(filters),
         {:ok, decoded} <- SevenZipLZMA.decode(:lzma2, properties, compressed, size) do
      original = Enum.reduce(reverse_filters, decoded, &reverse_delta/2)
      check_result(check, original, declared_check)
    else
      :error -> result(:invalid_or_unsupported_data)
      {:error, reason} -> result(reason)
    end
  end

  def verify(_, _, _, _, _), do: result(:invalid_or_unsupported_data)

  defp input_budget(compressed, size)
       when byte_size(compressed) <= @max_input and size <= @max_output,
       do: :ok

  defp input_budget(_, _), do: {:error, :verification_limit}

  defp check_kind(check) when check in [0, :none], do: {:ok, :none}
  defp check_kind(check) when check in [1, :crc32], do: {:ok, :crc32}
  defp check_kind(check) when check in [4, :crc64], do: {:ok, :crc64}
  defp check_kind(check) when check in [10, :sha256], do: {:ok, :sha256}
  defp check_kind(_), do: {:error, :unsupported_check}

  defp check_length(check, bytes) do
    expected = %{none: 0, crc32: 4, crc64: 8, sha256: 32}

    if byte_size(bytes) == Map.fetch!(expected, check),
      do: :ok,
      else: {:error, :invalid_check}
  end

  # Only LZMA2 can be last. At most three prior Delta filters are supported.
  # Reverse the length-preserving filters in decoder order.
  defp filter_chain(filters), do: filter_chain(filters, [], 0)

  defp filter_chain([%{id: 0x21, properties: <<prop>>}], reverse, _) when prop <= 40,
    do: {:ok, <<prop>>, reverse}

  defp filter_chain([%{id: 0x21}], _, _), do: {:error, :invalid_filter}

  defp filter_chain([%{id: 0x03, properties: <<prop>>} | rest], reverse, count) when count < 3,
    do: filter_chain(rest, [prop + 1 | reverse], count + 1)

  defp filter_chain([%{id: 0x03} | _], _, _), do: {:error, :invalid_filter}
  defp filter_chain([%{id: 0x21} | _], _, _), do: {:error, :invalid_filter}
  defp filter_chain([], _, _), do: {:error, :invalid_filter}
  defp filter_chain(_, _, _), do: {:error, :unsupported_filter}

  defp reverse_delta(distance, bytes) do
    history = :queue.from_list(List.duplicate(0, distance))
    delta(bytes, history, [])
  end

  defp delta(<<>>, _, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp delta(<<byte, rest::binary>>, history, acc) do
    {{:value, previous}, history} = :queue.out(history)
    decoded = band(byte + previous, 255)
    delta(rest, :queue.in(decoded, history), [decoded | acc])
  end

  defp check_result(:none, _, _), do: %{result(:no_check) | decoded_size_valid: true}

  defp check_result(kind, bytes, declared) do
    computed = compute(kind, bytes)
    valid = computed == declared

    %{
      verification: if(valid, do: :verified, else: :check_mismatch),
      check_valid: valid,
      check_computed: Base.encode16(computed, case: :lower),
      decoded_size_valid: true
    }
  end

  defp result(reason) do
    %{
      verification: reason,
      check_valid: nil,
      check_computed: nil,
      decoded_size_valid: nil
    }
  end

  defp compute(:crc32, bytes), do: <<:erlang.crc32(bytes)::little-32>>
  defp compute(:crc64, bytes), do: <<crc64(bytes, @crc64_mask)::little-64>>
  defp compute(:sha256, bytes), do: :crypto.hash(:sha256, bytes)

  defp crc64(<<>>, crc), do: bxor(crc, @crc64_mask)

  defp crc64(<<byte, rest::binary>>, crc) do
    index = band(bxor(crc, byte), 255)
    next = bxor(crc >>> 8, elem(@crc64_table, index))
    crc64(rest, next)
  end
end
