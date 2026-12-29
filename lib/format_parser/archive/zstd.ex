defmodule FormatParser.Archive.Zstd do
  @moduledoc "Bounded Zstandard frame and block inventory with optional OTP integrity verification."
  alias FormatParser.Archive
  alias FormatParser.Archive.{ZIPFields, ZstdFrame, ZstdSeek, ZstdVerify}
  @max_frames 1024
  @max_blocks 8192
  @verify_budget 8 * 1024 * 1024

  @doc "Recognizes skippable frame magic as well as standard Zstandard frames."
  @spec recognizable?(binary()) :: boolean()
  def recognizable?(<<magic::little-32, _::binary>>),
    do: magic == 0xFD2FB528 or magic in 0x184D2A50..0x184D2A5F

  def recognizable?(_), do: false

  @doc "Reads Zstandard metadata from supplied bytes without returning decoded content."
  @spec parse(binary()) :: Archive.t()
  def parse(file) do
    state =
      walk(file, %{
        offset: 0,
        frames: [],
        frame_count: 0,
        block_count: 0,
        budget: @verify_budget,
        warnings: []
      })

    frames = Enum.reverse(state.frames)
    seek = ZstdSeek.parse(file, frames)
    state = if seek && not seek.valid, do: warn(state, :invalid_zstd_seek_table), else: state

    complete =
      state.offset == byte_size(file) and state.warnings == [] and (is_nil(seek) or seek.valid)

    %Archive{
      format: :zstd,
      intrinsics: %{
        frames: frames,
        seek_table: seek,
        statistics: stats(frames),
        complete: complete,
        integrity_verified: complete and verified?(frames) and seek_verified?(seek),
        warnings: Enum.reverse(state.warnings),
        unparsed_bytes: byte_size(file) - state.offset,
        payload_extracted: false
      }
    }
  end

  defp walk(file, %{offset: offset} = state) when offset == byte_size(file), do: state

  defp walk(_, %{frame_count: count} = state) when count >= @max_frames,
    do: warn(state, :zstd_frame_limit)

  defp walk(file, state) do
    case ZIPFields.slice(file, state.offset, 4) do
      <<0xFD2FB528::little-32>> -> standard(file, state)
      <<magic::little-32>> when magic in 0x184D2A50..0x184D2A5F -> skippable(file, state, magic)
      _ -> warn(state, :unexpected_frame_magic)
    end
  end

  defp standard(file, state) do
    case ZstdFrame.parse(file, state.offset, @max_blocks - state.block_count) do
      {:ok, frame} ->
        {verification, consumed} =
          ZstdVerify.verify(binary_part(file, frame.offset, frame.length), frame, state.budget)

        frame = Map.merge(frame, verification)

        state =
          if frame.verification == :invalid,
            do: warn(state, :invalid_zstd_frame_content),
            else: state

        advance(
          file,
          %{
            state
            | block_count: state.block_count + frame.block_count,
              budget: state.budget - consumed
          },
          frame
        )

      {:error, issue} ->
        warn(state, issue)
    end
  end

  defp skippable(file, state, magic) do
    case ZIPFields.slice(file, state.offset + 4, 4) do
      <<size::little-32>> when state.offset + 8 + size <= byte_size(file) ->
        frame = %{
          type: :skippable,
          magic: magic,
          offset: state.offset,
          data_offset: state.offset + 8,
          payload_size: size,
          length: size + 8,
          end_offset: state.offset + 8 + size
        }

        advance(file, state, frame)

      _ ->
        warn(state, :truncated_skippable_frame)
    end
  end

  defp advance(file, state, frame),
    do:
      walk(file, %{
        state
        | offset: frame.end_offset,
          frames: [frame | state.frames],
          frame_count: state.frame_count + 1
      })

  defp warn(state, warning), do: %{state | warnings: [warning | state.warnings]}

  defp seek_verified?(nil), do: true
  defp seek_verified?(%{checksum_flag: false}), do: true
  defp seek_verified?(seek), do: Map.get(seek, :checksum_verified) == true

  defp verified?(frames) do
    standards = Enum.filter(frames, &(&1.type == :standard))
    standards != [] and Enum.all?(standards, &(Map.get(&1, :verification) == :verified))
  end

  defp stats(frames) do
    standards = Enum.filter(frames, &(&1.type == :standard))
    bytes = Enum.sum(Enum.map(standards, & &1.length))
    declared = sum_known(standards, :content_size)
    decoded = sum_known(standards, :uncompressed_size)
    blocks = Enum.flat_map(standards, & &1.blocks)
    skippable = Enum.filter(frames, &(&1.type == :skippable))

    %{
      frame_count: length(frames),
      standard_frame_count: length(standards),
      skippable_frame_count: length(frames) - length(standards),
      standard_frame_bytes: bytes,
      skippable_frame_bytes: Enum.sum(Enum.map(skippable, & &1.length)),
      stored_block_bytes: Enum.sum(Enum.map(blocks, & &1.stored_size)),
      blocks_by_type: Enum.frequencies_by(blocks, & &1.type),
      structural_uncompressed_bytes: sum_known(standards, :structural_uncompressed_size),
      declared_uncompressed_bytes: declared,
      verified_uncompressed_bytes: decoded,
      block_count: Enum.sum(Enum.map(standards, & &1.block_count)),
      compression_ratio: if(bytes > 0 and is_integer(declared), do: declared / bytes, else: nil)
    }
  end

  defp sum_known(frames, field) do
    values = Enum.map(frames, &Map.get(&1, field))
    if Enum.all?(values, &is_integer/1), do: Enum.sum(values), else: nil
  end
end
