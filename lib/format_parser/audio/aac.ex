defmodule FormatParser.Audio.AAC do
  @moduledoc """
  Extracts AAC ADTS and ADIF transport properties, program configurations and file tags.
  """

  alias FormatParser.Audio
  alias FormatParser.Audio.{AACADTS, AACConfig, ID3, MP3Tags}

  @doc "Parses a raw AAC stream, optionally surrounded by recognized ID3/APE tags."
  @spec parse(binary()) :: Audio.t() | {:error, binary()}
  def parse(file) do
    {leading, start} = ID3.leading(file)
    parse(file, leading, start)
  end

  @doc "Parses a stream with already decoded leading ID3 metadata."
  @spec parse(binary(), list(), non_neg_integer()) :: Audio.t() | {:error, binary()}
  def parse(file, leading, start) do
    {trailing, stop} = MP3Tags.trailing(file)
    {end_tag, stop} = ID3.trailing(file, stop)

    if start < stop do
      data = binary_part(file, start, stop - start)
      metadata = transport(data, start)
      tags = leading ++ if(end_tag, do: [end_tag], else: [])
      result(file, metadata, tags, trailing, start, stop)
    else
      {:error, file}
    end
  end

  defp result(file, nil, _, _, _, _), do: {:error, file}

  defp result(_, metadata, tags, trailing, start, stop) do
    %Audio{
      format: :aac,
      sample_rate_hz: metadata[:sample_rate_hz],
      num_audio_channels: metadata[:channels],
      intrinsics:
        Map.merge(
          trailing,
          Map.merge(metadata, %{
            id3v2: tags,
            tags: collect_tags(tags),
            audio_region_start: start,
            audio_region_end: stop
          })
        )
    }
  end

  defp transport(<<"ADIF", rest::binary>>, offset), do: adif(rest, offset)
  defp transport(data, offset), do: AACADTS.parse(data, offset)

  defp adif(rest, offset) do
    input_size = byte_size(rest)

    with {copyright, rest} <- copyright(rest),
         <<original::1, home::1, type::1, bitrate::23, count::4, rest::bitstring>> <- rest do
      {programs, remainder} = programs(rest, type, count + 1, [])
      complete = length(programs) == count + 1
      first = List.first(programs) || %{}

      %{
        transport: :adif,
        copyright_id: copyright,
        original: original == 1,
        home: home == 1,
        bitstream_type: if(type == 0, do: :cbr, else: :vbr),
        declared_bitrate_bps: bitrate,
        declared_program_count: count + 1,
        programs: programs,
        header_complete: complete,
        header_size: if(complete, do: 4 + input_size - div(bit_size(remainder), 8)),
        sample_rate_hz: first[:sample_rate_hz],
        channels: first[:channels],
        duration_seconds: nil,
        duration_source: nil,
        complete: false,
        header_offset: offset,
        warnings: if(complete, do: [:adif_payload_not_scanned], else: [:truncated_adif_program])
      }
    else
      _ -> %{transport: :adif, complete: false, warnings: [:truncated_adif_header]}
    end
  end

  defp copyright(<<0::1, rest::bitstring>>), do: {nil, rest}
  defp copyright(<<1::1, id::binary-size(9), rest::bitstring>>), do: {:binary.copy(id), rest}
  defp copyright(_), do: nil

  defp programs(rest, _, 0, acc), do: {Enum.reverse(acc), rest}

  defp programs(rest, type, count, acc) do
    with {fullness, rest} <- buffer_fullness(rest, type),
         {pce, rest} <- AACConfig.pce(rest) do
      programs(rest, type, count - 1, [Map.put(pce, :buffer_fullness, fullness) | acc])
    else
      _ -> {Enum.reverse(acc), rest}
    end
  end

  defp buffer_fullness(<<fullness::20, rest::bitstring>>, 0), do: {fullness, rest}
  defp buffer_fullness(rest, 1), do: {nil, rest}
  defp buffer_fullness(_, _), do: nil

  defp collect_tags(tags) do
    tags
    |> Enum.flat_map(fn tag ->
      Enum.flat_map(tag.tags, fn {key, values} -> Enum.map(values, &{key, &1}) end)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end
end
