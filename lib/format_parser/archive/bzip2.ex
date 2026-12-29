defmodule FormatParser.Archive.Bzip2 do
  @moduledoc """
  Bounded bit-exact Bzip2 stream and block metadata. Huffman/MTF/RLE2
  traversal locates end markers without searching compressed bytes.
  """
  import Bitwise
  alias FormatParser.Archive
  alias FormatParser.Archive.{Bzip2Block, Bzip2Verify, ZIPFields}

  @block_magic 0x314159265359
  @end_magic 0x177245385090
  @max_input 64 * 1024 * 1024
  @max_streams 1024
  @max_blocks 8192
  @max_symbols 2_000_000
  @max_bwt 4 * 1024 * 1024
  @max_verified 16 * 1024 * 1024

  @doc "Reads Bzip2 stream and block metadata without extracting file contents."
  @spec parse(binary()) :: Archive.t()
  def parse(bytes) do
    size = min(byte_size(bytes), @max_input)
    file = binary_part(bytes, 0, size)

    state = %{
      offset: 0,
      streams: [],
      count: 0,
      block_count: 0,
      symbols_left: @max_symbols,
      bwt_left: @max_bwt,
      verify_left: @max_verified,
      warnings: [],
      complete: false
    }

    state = walk(file, state)

    state =
      if size < byte_size(bytes),
        do: warn(%{state | complete: false}, :bzip2_input_limit),
        else: state

    streams = Enum.reverse(state.streams)

    %Archive{
      format: :bz2,
      intrinsics: %{
        streams: streams,
        statistics: stats(streams),
        complete: state.complete,
        integrity_verified: state.complete and verified?(streams),
        warnings: Enum.reverse(state.warnings),
        unparsed_bytes: byte_size(bytes) - state.offset,
        payload_extracted: false
      }
    }
  end

  defp walk(file, %{offset: offset} = state) when offset == byte_size(file),
    do: %{state | complete: true}

  defp walk(_, %{count: count} = state) when count >= @max_streams,
    do: warn(state, :bzip2_stream_limit)

  defp walk(file, state) do
    offset = state.offset

    case ZIPFields.slice(file, offset, 4) do
      <<"BZh", level>> when level in ?1..?9 ->
        block_size = (level - ?0) * 100_000

        stream = %{
          offset: offset,
          block_size_100k: level - ?0,
          block_size: block_size,
          start_bit: (offset + 4) * 8,
          blocks: [],
          block_count: 0,
          declared_combined: 0,
          computed_combined: 0,
          warnings: [],
          complete: false
        }

        scan(file, state, stream, stream.start_bit)

      <<"BZh", _>> ->
        warn(state, :invalid_bzip2_block_size)

      _ ->
        warn(
          state,
          if(state.count == 0,
            do: :truncated_bzip2_header,
            else: :unexpected_bzip2_trailing_bytes
          )
        )
    end
  end

  defp scan(file, state, stream, pos) do
    case marker(file, pos) do
      @block_magic -> block(file, state, stream, pos)
      @end_magic -> trailer(file, state, stream, pos)
      nil -> partial(state, stream, pos, :truncated_bzip2_marker)
      _ -> partial(state, stream, pos, :invalid_bzip2_marker)
    end
  end

  defp marker(file, pos) when pos + 48 <= bit_size(file) do
    <<_::size(pos), marker::48, _::bitstring>> = file
    marker
  end

  defp marker(_, _), do: nil

  defp block(_, %{block_count: count} = state, stream, pos) when count >= @max_blocks,
    do: partial(state, stream, pos, :bzip2_block_limit)

  defp block(_, %{symbols_left: left} = state, stream, pos) when left <= 0,
    do: partial(state, stream, pos, :bzip2_work_limit)

  defp block(_, %{bwt_left: left} = state, stream, pos) when left <= 0,
    do: partial(state, stream, pos, :bzip2_transform_budget)

  defp block(file, state, stream, pos) do
    limit = min(stream.block_size, state.bwt_left)

    case Bzip2Block.scan(file, pos, limit, state.symbols_left) do
      {:ok, details} ->
        accept(file, state, stream, pos, details)

      {:error, :bzip2_block_limit} when limit < stream.block_size ->
        partial(state, stream, pos, :bzip2_transform_budget)

      {:error, reason} ->
        partial(state, stream, pos, reason)
    end
  end

  defp accept(file, state, stream, pos, details) do
    {block, verification_budget, issues} = verify(details, state.verify_left)

    block =
      Map.merge(block, %{
        offset_bits: pos,
        compressed_bits: details.next_bit - pos,
        warnings: issues
      })

    stream = %{
      stream
      | blocks: [block | stream.blocks],
        block_count: stream.block_count + 1,
        declared_combined: combined(stream.declared_combined, block.crc32),
        computed_combined: combined(stream.computed_combined, block.crc32_computed),
        warnings: add_issues(stream.warnings, issues)
    }

    state = %{
      state
      | block_count: state.block_count + 1,
        symbols_left: state.symbols_left - details.symbols,
        bwt_left: state.bwt_left - details.bwt_size,
        verify_left: verification_budget
    }

    scan(file, state, stream, details.next_bit)
  end

  defp verify(%{randomized: true} = block, budget) do
    result =
      Map.merge(Map.delete(block, :bwt), %{
        uncompressed_size: nil,
        crc32_computed: nil,
        crc32_valid: nil,
        verification: :randomized_unsupported
      })

    {result, budget, [:unsupported_bzip2_randomized_verification]}
  end

  defp verify(block, budget) do
    transient = block.bwt
    block = Map.delete(block, :bwt)

    case Bzip2Verify.verify(transient, block.original_pointer, budget) do
      {:ok, result} ->
        verified_block(block, result, budget)

      :error ->
        result =
          Map.merge(block, %{
            uncompressed_size: nil,
            crc32_computed: nil,
            crc32_valid: false,
            verification: :invalid_bwt_rle
          })

        {result, budget, [:invalid_bzip2_bwt_rle]}
    end
  end

  defp verified_block(block, %{crc32_computed: nil} = info, _) do
    result = Map.merge(block, Map.merge(info, %{crc32_valid: nil, verification: :output_budget}))
    {result, 0, [:bzip2_crc_verification_budget]}
  end

  defp verified_block(block, info, budget) do
    valid = info.crc32_computed == block.crc32
    result = Map.merge(block, Map.merge(info, %{crc32_valid: valid, verification: :checked}))
    {result, budget - info.uncompressed_size, if(valid, do: [], else: [:invalid_bzip2_block_crc])}
  end

  defp combined(nil, _), do: nil
  defp combined(_, nil), do: nil

  defp combined(previous, crc),
    do: bxor(band(bor(bsl(previous, 1), bsr(previous, 31)), 0xFFFFFFFF), crc)

  defp trailer(file, state, stream, pos) do
    end_bit = pos + 80
    finish = div(end_bit + 7, 8)
    pad_count = finish * 8 - end_bit

    if finish <= byte_size(file) do
      <<_::size(pos + 48), crc::32, pad::size(pad_count), _::bitstring>> = file

      finish_stream(file, state, stream, %{
        offset_bits: pos,
        crc: crc,
        end_bit: end_bit,
        finish: finish,
        padding_bits: pad_count,
        padding_value: pad
      })
    else
      partial(state, stream, pos, :truncated_bzip2_trailer)
    end
  end

  defp finish_stream(file, state, stream, trailer) do
    declared_valid = stream.declared_combined == trailer.crc

    computed_valid =
      if not is_nil(stream.computed_combined), do: stream.computed_combined == trailer.crc

    issues = trailer_issues(declared_valid, computed_valid, trailer.padding_value)

    result = %{
      trailer_offset_bits: trailer.offset_bits,
      end_bit: trailer.end_bit,
      end_offset: trailer.finish,
      stream_size: trailer.finish - stream.offset,
      padding_bits: trailer.padding_bits,
      padding_value: trailer.padding_value,
      combined_crc32: trailer.crc,
      combined_crc32_from_declarations: stream.declared_combined,
      combined_crc32_computed: stream.computed_combined,
      combined_crc32_consistent: declared_valid,
      combined_crc32_valid: computed_valid,
      complete: true
    }

    stream = normalize_stream(Map.merge(stream, result), issues)

    state = %{
      state
      | streams: [stream | state.streams],
        count: state.count + 1,
        offset: trailer.finish,
        warnings: add_issues(state.warnings, stream.warnings)
    }

    walk(file, state)
  end

  defp trailer_issues(declared, computed, padding) do
    if(declared, do: [], else: [:invalid_bzip2_declared_combined_crc]) ++
      if(computed == false, do: [:invalid_bzip2_combined_crc], else: []) ++
      if(padding == 0, do: [], else: [:nonzero_bzip2_padding])
  end

  defp partial(state, stream, pos, reason) do
    stream = stream |> Map.put(:stopped_at_bit, pos) |> normalize_stream([reason])

    %{
      state
      | streams: [stream | state.streams],
        offset: div(pos, 8),
        warnings: add_issues(state.warnings, stream.warnings)
    }
  end

  defp normalize_stream(stream, issues) do
    blocks = Enum.reverse(stream.blocks)
    known = Enum.sum(Enum.map(blocks, &(&1.uncompressed_size || 0)))
    total = if stream.complete and Enum.all?(blocks, &is_integer(&1.uncompressed_size)), do: known

    stream
    |> Map.drop([:declared_combined, :computed_combined])
    |> Map.merge(%{
      blocks: blocks,
      uncompressed_size: total,
      known_uncompressed_size: known,
      compression_ratio: ZIPFields.ratio(Map.get(stream, :stream_size), total),
      warnings: Enum.reverse(add_issues(stream.warnings, issues))
    })
  end

  defp stats(streams) do
    blocks = Enum.flat_map(streams, & &1.blocks)
    finished = Enum.filter(streams, & &1.complete)
    known = Enum.sum(Enum.map(streams, & &1.known_uncompressed_size))

    %{
      stream_count: length(streams),
      complete_streams: length(finished),
      block_count: length(blocks),
      transformed_bytes: Enum.sum(Enum.map(blocks, & &1.bwt_size)),
      known_uncompressed_bytes: known,
      compressed_bytes: Enum.sum(Enum.map(finished, & &1.stream_size)),
      compression_ratio: aggregate_ratio(streams, finished, known),
      verified_blocks: Enum.count(blocks, &(&1.crc32_valid == true)),
      unknown_size_blocks: Enum.count(blocks, &is_nil(&1.uncompressed_size))
    }
  end

  defp aggregate_ratio(streams, finished, known) do
    if length(streams) == length(finished) and
         Enum.all?(streams, &is_integer(&1.uncompressed_size)),
       do: ZIPFields.ratio(Enum.sum(Enum.map(finished, & &1.stream_size)), known)
  end

  defp verified?([]), do: false

  defp verified?(streams),
    do:
      Enum.all?(
        streams,
        &(&1.complete and &1.combined_crc32_valid == true and
            Enum.all?(&1.blocks, fn block -> block.crc32_valid == true end))
      )

  defp add_issues(warnings, issues),
    do:
      Enum.reduce(issues, warnings, fn issue, acc ->
        if issue in acc or length(acc) >= 128, do: acc, else: [issue | acc]
      end)

  defp warn(state, reason), do: %{state | warnings: add_issues(state.warnings, [reason])}
end
