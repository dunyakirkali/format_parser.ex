defmodule FormatParser.Audio.WAV do
  @moduledoc """
  Extracts RIFF, RIFX, RF64 and BW64 WAVE metadata without decoding samples.
  Reads the entire bounded chunk directory, including metadata after audio data.
  """
  alias FormatParser.Audio
  alias FormatParser.Audio.{WAVChunks, WAVMetadata}

  @doc "Parses WAVE metadata, retaining unknown chunks and reporting malformed structures."
  @spec parse(binary()) :: Audio.t() | {:error, binary()}
  def parse(<<kind::binary-size(4), _::binary-size(4), "WAVE", _::binary>> = file)
      when kind in ["RIFF", "RIFX", "RF64", "BW64"] do
    {container, chunks, warnings} = WAVChunks.parse(file)
    {entries, metadata_warnings} = WAVMetadata.parse(chunks, container.byte_order)
    format = first_value(entries, "fmt ")
    fact = first_value(entries, "fact")
    {data, silence} = audio_data(entries)
    {samples, source} = sample_count(container.ds64, fact, format, data, silence)

    intrinsics =
      Map.merge(container, %{
        wave_format: format,
        byte_rate: format[:byte_rate],
        block_align: format[:block_align],
        bits_per_sample: format[:bits_per_sample],
        codec: format[:codec],
        data_chunks: data,
        data_bytes: Enum.reduce(data, 0, &(&1.available_size + &2)),
        silence_samples: silence,
        sample_count: samples,
        sample_count_source: source,
        duration_seconds: duration(samples, format[:sample_rate_hz]),
        chunks: entries,
        warnings: warnings ++ metadata_warnings ++ format_warnings(format)
      })

    %Audio{
      format: :wav,
      sample_rate_hz: format[:sample_rate_hz],
      num_audio_channels: format[:channels],
      intrinsics: intrinsics
    }
  end

  def parse(file), do: {:error, file}

  defp first_value(entries, id) do
    Enum.find_value(entries, %{}, fn entry ->
      if entry.id == id and entry.complete and is_map(entry[:value]), do: entry.value
    end)
  end

  defp audio_data(entries) do
    all =
      Enum.flat_map(entries, fn
        %{id: "LIST", value: %{type: "wavl", entries: nested}} -> nested
        entry -> [entry]
      end)

    data = Enum.filter(all, &(&1.id == "data"))

    silence =
      Enum.reduce(all, 0, fn
        %{id: "slnt", sample_count: count, complete: true}, acc -> acc + count
        _, acc -> acc
      end)

    {data, silence}
  end

  defp sample_count(%{sample_count: count}, _, _, _, _) when is_integer(count) and count > 0,
    do: {count, :ds64}

  defp sample_count(_, %{sample_count: count}, _, _, _) when count > 0 and count < 0xFFFFFFFF,
    do: {count, :fact}

  defp sample_count(_, _, %{codec: codec, block_align: align}, data, silence)
       when codec in [:pcm, :ieee_float, :alaw, :mulaw] and align > 0 do
    if (data != [] or silence > 0) and
         Enum.all?(data, &(&1.complete and rem(&1.size, align) == 0)) do
      {Enum.reduce(data, silence, &(div(&1.size, align) + &2)), :data}
    else
      {nil, nil}
    end
  end

  defp sample_count(_, _, _, _, _), do: {nil, nil}

  defp duration(samples, rate) when is_integer(samples) and is_integer(rate) and rate > 0,
    do: samples / rate

  defp duration(_, _), do: nil

  defp format_warnings(format) when map_size(format) == 0, do: [:missing_or_invalid_format]
  defp format_warnings(%{extra_complete: false}), do: [:truncated_format_extension]

  defp format_warnings(%{format_tag: 0xFFFE} = format) do
    if Map.has_key?(format, :subformat_guid), do: [], else: [:truncated_extensible_format]
  end

  defp format_warnings(_), do: []
end
