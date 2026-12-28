defmodule FormatParser.Audio.AIFF do
  @moduledoc """
  Reads AIFF/AIFF-C FORM chunks without decoding sound data. Chunks may
  occur in any order, including metadata after SSND.
  """
  alias FormatParser.Audio
  alias FormatParser.Audio.AIFFMetadata

  @max_chunks 4096
  @max_metadata_bytes 8 * 1024 * 1024
  @max_records 16_384

  @doc "Parses a recognized AIFF or AIFF-C container."
  @spec parse(binary()) :: Audio.t() | {:error, binary()}
  def parse(<<"FORM", size::32, kind::binary-size(4), payload::binary>>)
      when kind in ["AIFF", "AIFC"] do
    declared = max(size - 4, 0)
    available = min(declared, byte_size(payload))
    data = binary_part(payload, 0, available)
    state = %{kind: kind, left: @max_chunks, bytes: @max_metadata_bytes, records: @max_records}
    {chunks, issues} = scan(data, 12, state, [], [])
    common = first(chunks, "COMM") || %{}
    sounds = values(chunks, "SSND")
    markers = Enum.flat_map(values(chunks, "MARK"), &Map.get(&1, :markers, []))
    comments = Enum.flat_map(values(chunks, "COMT"), &Map.get(&1, :comments, []))
    byte_count = Enum.reduce(sounds, 0, &(&1.available_data_size + &2))
    {sample_count, duration, duration_source} = timing(common)

    warnings =
      size_warnings(size, declared, byte_size(payload)) ++
        issues ++
        structure_warnings(chunks, common, sounds, kind)

    %Audio{
      format: if(kind == "AIFF", do: :aiff, else: :aifc),
      num_audio_channels: common[:channels],
      sample_rate_hz: common[:sample_rate_hz],
      intrinsics: %{
        container: kind,
        form_size: size,
        byte_order: :big,
        trailing_bytes: max(byte_size(payload) - declared, 0),
        common: common,
        num_frames: common[:num_frames],
        bits_per_sample: common[:bits_per_sample],
        compression_type: common[:compression_type],
        compression_name: common[:compression_name],
        codec: common[:codec],
        duration_seconds: duration,
        duration_source: duration_source,
        sample_count: sample_count,
        sound_data: sounds,
        sound_data_bytes: byte_count,
        average_bitrate_bps: bitrate(byte_count, duration, sounds),
        markers: markers,
        comments: comments,
        instrument: first(chunks, "INST"),
        format_version: first(chunks, "FVER"),
        text: text(chunks),
        chunks: chunks,
        warnings: warnings
      }
    }
  end

  def parse(file), do: {:error, file}

  defp scan(<<>>, _, _, acc, issues), do: {Enum.reverse(acc), Enum.reverse(issues)}

  defp scan(_, offset, %{left: 0}, acc, issues),
    do: {Enum.reverse(acc), Enum.reverse([{:chunk_count_limit, offset} | issues])}

  defp scan(<<id::binary-size(4), size::32, rest::binary>>, offset, state, acc, issues) do
    available = min(size, byte_size(rest))
    payload = binary_part(rest, 0, available)

    entry = %{
      id: :binary.copy(id),
      offset: offset,
      data_offset: offset + 8,
      size: size,
      available_size: available,
      complete: available == size
    }

    {value, warnings, next} = decode(entry, payload, state)
    entry = Map.put(entry, :value, value)
    issues = Enum.reduce(warnings, issues, &[{&1, offset} | &2])
    next_chunk(rest, entry, next, [entry | acc], issues)
  end

  defp scan(_, offset, _, acc, issues),
    do: {Enum.reverse(acc), Enum.reverse([{:truncated_chunk_header, offset} | issues])}

  defp next_chunk(_, %{complete: false, offset: offset}, _, acc, issues),
    do: {Enum.reverse(acc), Enum.reverse([{:truncated_chunk, offset} | issues])}

  defp next_chunk(rest, entry, state, acc, issues) do
    padded = entry.size + rem(entry.size, 2)

    if padded <= byte_size(rest) do
      tail = binary_part(rest, padded, byte_size(rest) - padded)
      scan(tail, entry.data_offset + padded, %{state | left: state.left - 1}, acc, issues)
    else
      {Enum.reverse(acc), Enum.reverse([{:missing_chunk_padding, entry.offset} | issues])}
    end
  end

  defp decode(entry, payload, state) do
    cost = AIFFMetadata.cost(entry.id, payload)

    cond do
      cost > state.bytes ->
        {nil, [:metadata_decode_budget], state}

      not entry.complete and entry.id != "SSND" ->
        {nil, [], state}

      true ->
        {value, issues, used} = AIFFMetadata.parse(entry, payload, state.kind, state.records)
        {value, issues, %{state | bytes: state.bytes - cost, records: state.records - used}}
    end
  end

  defp values(chunks, id), do: for(c <- chunks, c.id == id, is_map(c.value), do: c.value)
  defp first(chunks, id), do: List.first(values(chunks, id))

  defp text(chunks) do
    chunks
    |> Enum.filter(&(&1.id in ["NAME", "AUTH", "(c) ", "ANNO"] and is_map(&1.value)))
    |> Enum.group_by(& &1.id, & &1.value.text)
  end

  # COMM stores codec packet counts for commonly used block-coded AIFF-C codecs.
  # Preserve the raw num_frames and expose decoded sample frames separately.
  defp timing(%{num_frames: count, sample_rate_hz: rate, codec: codec})
       when is_number(rate) and rate > 0 do
    case samples_per_packet(codec) do
      nil ->
        {nil, nil, nil}

      1 ->
        {count, count / rate, :comm_sample_frames}

      samples ->
        decoded = count * samples
        {decoded, decoded / rate, :comm_packet_count}
    end
  end

  defp timing(_), do: {nil, nil, nil}

  defp samples_per_packet(codec)
       when codec in [
              :pcm_signed_big,
              :pcm_signed_little,
              :pcm_unsigned,
              :float32_big,
              :float64_big,
              :alaw,
              :mulaw
            ],
       do: 1

  defp samples_per_packet(:ima_adpcm), do: 64
  defp samples_per_packet(codec) when codec in [:mace3, :mace6], do: 6
  defp samples_per_packet(codec) when codec in [:gsm, :qcelp], do: 160
  defp samples_per_packet(_), do: nil

  defp bitrate(bytes, duration, sounds) when is_number(duration) and duration > 0 do
    if sounds != [] and Enum.all?(sounds, & &1.complete), do: 8 * bytes / duration
  end

  defp bitrate(_, _, _), do: nil

  defp size_warnings(size, declared, available) do
    []
    |> flag(size < 4 or declared > available, :invalid_or_truncated_form_size)
    |> flag(declared < available, :trailing_bytes)
  end

  defp structure_warnings(chunks, common, sounds, kind) do
    missing =
      []
      |> flag(map_size(common) == 0, :missing_or_invalid_comm)
      |> flag((common[:num_frames] || 0) > 0 and sounds == [], :missing_or_invalid_ssnd)
      |> flag(
        kind == "AIFC" and not is_map_key(first(chunks, "FVER") || %{}, :timestamp),
        :missing_or_invalid_fver
      )

    duplicate =
      for id <- ["COMM", "SSND", "FVER", "MARK", "INST", "COMT", "AESD", "NAME", "AUTH", "(c) "],
          Enum.count(chunks, &(&1.id == id)) > 1,
          do: {:duplicate_chunk, id}

    missing ++ duplicate
  end

  defp flag(list, true, item), do: [item | list]
  defp flag(list, false, _), do: list
end
