defmodule FormatParser.Archive.ZstdVerify do
  @moduledoc """
  Bounded verification of a structurally inventoried Zstandard frame.

  Uses OTP 28+'s bundled Zstandard decoder when available. The frame header
  and exact block layout are rechecked before native decoding; dictionary
  frames, excessive windows and potentially excessive output remain opaque.
  The decoded bytes are transient and are never exposed in metadata.
  """

  import Bitwise

  @max_window 8 * 1024 * 1024
  @max_input 8 * 1024 * 1024
  @max_output 8 * 1024 * 1024
  @max_block 128 * 1024
  @mask64 0xFFFFFFFFFFFFFFFF
  @p1 0x9E3779B185EBCA87
  @p2 0xC2B2AE3D27D4EB4F
  @p3 0x165667B19E3779F9
  @p4 0x85EBCA77C2B2AE63
  @p5 0x27D4EB2F165667C5

  @doc "Verify one exact frame within the caller's remaining output budget."
  @spec verify(binary(), map(), non_neg_integer()) :: {map(), non_neg_integer()}
  def verify(bytes, frame, budget)
      when is_binary(bytes) and is_map(frame) and is_integer(budget) and budget >= 0 do
    budget = min(budget, @max_output)

    case plan(bytes, frame, budget) do
      {:ok, bound} -> native_verify(bytes, frame, bound, budget)
      {:error, status} -> {result(status), 0}
    end
  end

  def verify(_, _, _), do: {result(:invalid), 0}

  defp plan(bytes, frame, budget) do
    with :ok <- declared_limits(bytes, frame, budget),
         :ok <- available(),
         {:ok, header} <- native_header(bytes),
         :ok <- matching_header(header, frame),
         {:ok, bound} <- block_plan(bytes, header, frame, budget),
         true <- is_nil(frame.content_size) or frame.content_size <= bound do
      {:ok, bound}
    else
      false -> {:error, :invalid}
      error -> error
    end
  end

  defp declared_limits(_, %{dictionary_id: id}, _) when is_integer(id) and id > 0,
    do: {:error, :dictionary_required}

  defp declared_limits(
         bytes,
         %{window_size: window, content_size: size, dictionary_id: id},
         budget
       )
       when is_integer(window) and window >= 0 and id in [nil, 0] do
    cond do
      not valid_size?(size) -> {:error, :invalid}
      byte_size(bytes) > @max_input or window > @max_window -> {:error, :limit}
      is_integer(size) and size > budget -> {:error, :limit}
      true -> :ok
    end
  end

  defp declared_limits(_, _, _), do: {:error, :invalid}
  defp valid_size?(nil), do: true
  defp valid_size?(size), do: is_integer(size) and size >= 0

  defp available do
    if Code.ensure_loaded?(:zstd) and function_exported?(:zstd, :decompress, 2) and
         function_exported?(:zstd, :get_frame_header, 1),
       do: :ok,
       else: {:error, :unsupported}
  end

  # Dynamic dispatch avoids a compile-time dependency on the module on older OTP.
  defp native_call(function, arguments), do: apply(:zstd, function, arguments)

  defp native_header(bytes) do
    case native_call(:get_frame_header, [bytes]) do
      {:ok, header} when is_map(header) -> {:ok, header}
      _ -> {:error, :invalid}
    end
  rescue
    _ -> {:error, :invalid}
  end

  defp matching_header(
         %{
           frameType: :ZSTD_frame,
           windowSize: window,
           frameContentSize: size,
           dictID: dictionary,
           checksumFlag: check
         },
         %{window_size: window, content_size: declared, dictionary_id: dict, checksum: checksum}
       ) do
    known_size = if size == :undefined, do: nil, else: size

    if known_size == declared and dictionary == (dict || 0) and check == is_integer(checksum),
      do: :ok,
      else: {:error, :invalid}
  end

  defp matching_header(_, _), do: {:error, :invalid}

  defp block_plan(bytes, %{headerSize: header_size, blockSizeMax: native_max}, frame, budget)
       when is_integer(header_size) and header_size >= 6 and is_integer(native_max) and
              native_max in 0..@max_block do
    maximum = min(min(frame.window_size, @max_block), native_max)
    blocks(bytes, Map.get(frame, :blocks), header_size, 0, maximum, budget, frame.checksum)
  end

  defp block_plan(_, _, _, _), do: {:error, :invalid}

  defp blocks(bytes, [descriptor | tail], pos, bound, maximum, budget, checksum)
       when pos + 3 <= byte_size(bytes) do
    <<header::little-24>> = binary_part(bytes, pos, 3)
    last = band(header, 1) == 1
    type = block_type(band(header >>> 1, 3))
    size = header >>> 3

    with {:ok, stored, addition} <- block(descriptor, type, size, maximum),
         true <- last == (tail == []) and pos + 3 + stored <= byte_size(bytes),
         :ok <- within_budget(bound + addition, budget) do
      next_block(bytes, tail, pos + 3 + stored, bound + addition, maximum, budget, checksum)
    else
      false -> {:error, :invalid}
      error -> error
    end
  end

  defp blocks(_, _, _, _, _, _, _), do: {:error, :invalid}

  defp next_block(bytes, [], pos, bound, _, _, checksum) do
    if trailer?(bytes, pos, checksum), do: {:ok, bound}, else: {:error, :invalid}
  end

  defp next_block(bytes, tail, pos, bound, maximum, budget, checksum),
    do: blocks(bytes, tail, pos, bound, maximum, budget, checksum)

  defp block(%{type: :raw, size: size, stored_size: size}, :raw, size, maximum)
       when size <= maximum,
       do: {:ok, size, size}

  defp block(%{type: :rle, size: size, stored_size: 1}, :rle, size, maximum)
       when size <= maximum,
       do: {:ok, 1, size}

  defp block(%{type: :compressed, size: size, stored_size: size}, :compressed, size, maximum)
       when size <= maximum,
       do: {:ok, size, maximum}

  defp block(_, _, _, _), do: {:error, :invalid}

  defp block_type(0), do: :raw
  defp block_type(1), do: :rle
  defp block_type(2), do: :compressed
  defp block_type(3), do: :reserved

  defp within_budget(bound, budget) when bound <= budget, do: :ok
  defp within_budget(_, _), do: {:error, :limit}

  defp trailer?(bytes, pos, nil), do: pos == byte_size(bytes)

  defp trailer?(bytes, pos, checksum) when is_integer(checksum) and pos + 4 == byte_size(bytes) do
    <<actual::little-32>> = binary_part(bytes, pos, 4)
    checksum == actual
  end

  defp trailer?(_, _, _), do: false

  defp native_verify(bytes, frame, bound, budget) do
    case decoded(bytes) do
      {:ok, data} when byte_size(data) <= bound ->
        finish(data, frame, bound)

      {:ok, _} ->
        {result(:invalid), budget}

      :error ->
        # A corrupt frame may fail after output has been generated. Conservatively
        # reserve its whole structural bound rather than allow unlimited retries.
        {result(:invalid), bound}
    end
  end

  defp decoded(bytes) do
    {:ok, IO.iodata_to_binary(native_call(:decompress, [bytes, %{windowLogMax: 23}]))}
  rescue
    _ -> :error
  end

  defp finish(data, frame, bound) do
    size = byte_size(data)
    hash = band(xxh64(data), 0xFFFFFFFF)
    valid = if is_integer(frame.checksum), do: hash == frame.checksum

    if (is_nil(frame.content_size) or size == frame.content_size) and valid != false do
      {%{
         verification: :verified,
         uncompressed_size: size,
         checksum_verified: valid,
         content_hash32: hash
       }, size}
    else
      {%{result(:invalid) | checksum_verified: valid}, bound}
    end
  end

  defp result(status),
    do: %{
      verification: status,
      uncompressed_size: nil,
      checksum_verified: nil,
      content_hash32: nil
    }

  # XXH64, seed zero, from the published xxHash algorithm specification.
  # The Zstandard content/seekable checksums store its low 32 bits.
  defp xxh64(bytes) do
    {acc, tail} = hash_start(bytes)
    acc = u64(acc + byte_size(bytes))
    acc = hash_tail(tail, acc)
    acc = u64(bxor(acc, acc >>> 33) * @p2)
    acc = u64(bxor(acc, acc >>> 29) * @p3)
    bxor(acc, acc >>> 32)
  end

  defp hash_start(bytes) when byte_size(bytes) >= 32 do
    {tail, a, b, c, d} = stripes(bytes, u64(@p1 + @p2), @p2, 0, u64(-@p1))
    acc = u64(rot(a, 1) + rot(b, 7) + rot(c, 12) + rot(d, 18))

    {Enum.reduce([a, b, c, d], acc, fn lane, hash ->
       u64(bxor(hash, round(0, lane)) * @p1 + @p4)
     end), tail}
  end

  defp hash_start(bytes), do: {@p5, bytes}

  defp stripes(
         <<a::little-64, b::little-64, c::little-64, d::little-64, rest::binary>>,
         w,
         x,
         y,
         z
       ),
       do: stripes(rest, round(w, a), round(x, b), round(y, c), round(z, d))

  defp stripes(bytes, a, b, c, d), do: {bytes, a, b, c, d}

  defp round(acc, lane), do: u64(rot(u64(acc + lane * @p2), 31) * @p1)

  defp hash_tail(<<word::little-64, rest::binary>>, acc),
    do: hash_tail(rest, u64(rot(bxor(acc, round(0, word)), 27) * @p1 + @p4))

  defp hash_tail(<<word::little-32, rest::binary>>, acc),
    do: hash_tail(rest, u64(rot(bxor(acc, u64(word * @p1)), 23) * @p2 + @p3))

  defp hash_tail(<<byte, rest::binary>>, acc),
    do: hash_tail(rest, u64(rot(bxor(acc, u64(byte * @p5)), 11) * @p1))

  defp hash_tail(<<>>, acc), do: acc

  defp u64(n), do: band(n, @mask64)
  defp rot(n, bits), do: u64(bor(n <<< bits, n >>> (64 - bits)))
end
