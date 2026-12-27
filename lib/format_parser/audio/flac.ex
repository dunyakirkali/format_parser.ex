defmodule FormatParser.Audio.FLAC do
  @moduledoc """
  Reads native FLAC file-level metadata (RFC 9639, section 8).
  Frame data is not decoded or scanned. Metadata is bounded and retains
  the order and offsets of every observed block.
  """

  alias FormatParser.Audio
  alias FormatParser.Audio.FLACMetadata

  @max_blocks 4096
  @max_decode_bytes 8 * 1024 * 1024
  @max_records 16_384

  @doc "Parses native FLAC, including partial metadata when the file is truncated."
  @spec parse(binary()) :: Audio.t() | {:error, binary()}
  def parse(<<"fLaC", rest::binary>>) do
    {blocks, audio_offset, warnings} =
      walk(rest, 4, [], [], @max_blocks, {@max_decode_bytes, @max_records})

    streaminfo = streaminfo(blocks)
    warnings = warnings ++ structure_warnings(blocks, streaminfo)

    %Audio{
      format: :flac,
      sample_rate_hz: streaminfo[:sample_rate_hz],
      num_audio_channels: streaminfo[:channels],
      intrinsics: %{
        streaminfo: streaminfo,
        bits_per_sample: streaminfo[:bits_per_sample],
        total_samples: streaminfo[:total_samples],
        duration_seconds: streaminfo[:duration_seconds],
        metadata_blocks: blocks,
        tags: tags(blocks),
        metadata_complete: not is_nil(audio_offset),
        audio_offset: audio_offset,
        audio_bytes: audio_bytes(rest, audio_offset),
        warnings: warnings
      }
    }
  end

  def parse(file), do: {:error, file}

  defp walk(_, _, blocks, warnings, 0, _) do
    finish(blocks, nil, [:metadata_block_limit | warnings])
  end

  defp walk(<<last::1, type::7, size::24, rest::binary>>, offset, blocks, warnings, left, budget) do
    available = min(size, byte_size(rest))
    payload = binary_part(rest, 0, available)
    next_offset = offset + 4 + available

    entry = %{
      type: type,
      kind: FLACMetadata.kind(type),
      last: last == 1,
      offset: offset,
      data_offset: offset + 4,
      size: size,
      available_size: available,
      complete: available == size
    }

    {value, issues, next_budget} = decode(entry, payload, budget)
    entry = Map.put(entry, :value, value)
    warnings = Enum.reduce(issues, warnings, &[{&1, offset} | &2])
    blocks = [entry | blocks]

    cond do
      available < size ->
        finish(blocks, nil, [{:truncated_metadata_block, offset} | warnings])

      last == 1 ->
        finish(blocks, next_offset, warnings)

      true ->
        tail = binary_part(rest, available, byte_size(rest) - available)
        walk(tail, next_offset, blocks, warnings, left - 1, next_budget)
    end
  end

  defp walk(_, offset, blocks, warnings, _, _) do
    finish(blocks, nil, [{:missing_or_truncated_metadata_header, offset} | warnings])
  end

  defp decode(%{complete: false}, _, budget), do: {nil, [], budget}

  defp decode(entry, payload, {bytes, records} = budget) do
    cost = FLACMetadata.decode_cost(entry.type, payload)

    if cost <= bytes do
      {value, issues, used} = FLACMetadata.parse(entry.type, payload, entry.data_offset, records)
      {value, issues, {bytes - cost, records - used}}
    else
      {nil, [:metadata_decode_budget], budget}
    end
  end

  defp finish(blocks, offset, warnings),
    do: {Enum.reverse(blocks), offset, Enum.reverse(warnings)}

  defp streaminfo([%{type: 0, value: value} | _]) when is_map(value), do: value
  defp streaminfo(_), do: %{}

  defp tags(blocks) do
    blocks
    |> Enum.flat_map(fn
      %{type: 4, value: %{fields: fields}} -> Enum.filter(fields, & &1.valid)
      _ -> []
    end)
    |> Enum.group_by(& &1.key, & &1.value)
  end

  defp structure_warnings(blocks, streaminfo) do
    missing = if map_size(streaminfo) == 0, do: [:missing_or_invalid_streaminfo], else: []

    duplicates =
      for type <- [0, 3, 4, 5],
          Enum.count(blocks, &(&1.type == type)) > 1,
          do: {:duplicate_metadata_block, type}

    missing ++ duplicates
  end

  defp audio_bytes(_, nil), do: nil
  defp audio_bytes(rest, offset), do: byte_size(rest) + 4 - offset
end
