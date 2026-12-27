defmodule FormatParser.Audio.WAVFormat do
  @moduledoc false
  import Bitwise
  import FormatParser.Audio.WAVChunks, only: [uint: 2]

  @speakers [
    :front_left,
    :front_right,
    :front_center,
    :low_frequency,
    :back_left,
    :back_right,
    :front_left_of_center,
    :front_right_of_center,
    :back_center,
    :side_left,
    :side_right,
    :top_center,
    :top_front_left,
    :top_front_center,
    :top_front_right,
    :top_back_left,
    :top_back_center,
    :top_back_right
  ]

  @doc "Decodes WAVEFORMAT, WAVEFORMATEX and WAVEFORMATEXTENSIBLE."
  @spec parse(binary(), :little | :big) :: map() | nil
  def parse(
        <<tag::binary-size(2), channels::binary-size(2), rate::binary-size(4),
          bytes::binary-size(4), align::binary-size(2), bits::binary-size(2), rest::binary>>,
        endian
      ) do
    tag = uint(tag, endian)

    base = %{
      format_tag: tag,
      codec: codec(tag),
      channels: uint(channels, endian),
      sample_rate_hz: uint(rate, endian),
      byte_rate: uint(bytes, endian),
      block_align: uint(align, endian),
      bits_per_sample: uint(bits, endian)
    }

    Map.merge(base, extension(rest, tag, endian))
  end

  def parse(_, _), do: nil

  defp extension(<<length::binary-size(2), data::binary>>, tag, endian) do
    size = uint(length, endian)
    extra = binary_part(data, 0, min(size, byte_size(data)))

    fields = %{
      extra_size: size,
      extra_complete: size <= byte_size(data),
      extra_data: :binary.copy(extra)
    }

    Map.merge(fields, codec_extension(extra, tag, endian))
  end

  defp extension(<<>>, _, _), do: %{}
  defp extension(_, _, _), do: %{extra_complete: false}

  defp codec_extension(
         <<samples::binary-size(2), mask::binary-size(4), guid::binary-size(16), _::binary>>,
         0xFFFE,
         endian
       ) do
    mask = uint(mask, endian)
    subtype = subformat(guid, endian)

    %{
      sample_union: uint(samples, endian),
      channel_mask: mask,
      speaker_positions:
        for({name, bit} <- Enum.with_index(@speakers), (mask &&& 1 <<< bit) != 0, do: name),
      subformat_guid: :binary.copy(guid),
      subformat_tag: subtype,
      codec: codec(subtype)
    }
    |> sample_union(subtype)
  end

  defp codec_extension(
         <<samples::binary-size(2), count::binary-size(2), rest::binary>>,
         2,
         endian
       ) do
    count = uint(count, endian)

    coefficients =
      for <<a::binary-size(2),
            b::binary-size(2) <- binary_part(rest, 0, min(min(count, 4096) * 4, byte_size(rest)))>>,
          do: {signed(uint(a, endian)), signed(uint(b, endian))}

    %{
      samples_per_block: uint(samples, endian),
      coefficient_count: count,
      coefficients: coefficients,
      coefficients_complete: length(coefficients) == count
    }
  end

  defp codec_extension(<<samples::binary-size(2), _::binary>>, 0x11, endian),
    do: %{samples_per_block: uint(samples, endian)}

  defp codec_extension(_, _, _), do: %{}

  defp sample_union(fields, tag) when tag in [1, 3],
    do: Map.put(fields, :valid_bits_per_sample, fields.sample_union)

  defp sample_union(fields, _), do: fields

  defp signed(value) when value >= 0x8000, do: value - 0x10000
  defp signed(value), do: value

  defp subformat(
         <<tag::little-32, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71>>,
         :little
       ) do
    tag
  end

  defp subformat(<<tag::big-32, 0, 0, 0, 0x10, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71>>, :big),
    do: tag

  defp subformat(_, _), do: nil

  defp codec(1), do: :pcm
  defp codec(2), do: :ms_adpcm
  defp codec(3), do: :ieee_float
  defp codec(6), do: :alaw
  defp codec(7), do: :mulaw
  defp codec(0x11), do: :ima_adpcm
  defp codec(0x50), do: :mpeg
  defp codec(0x55), do: :mp3
  defp codec(0xFF), do: :aac
  defp codec(0xFFFE), do: :extensible
  defp codec(_), do: :unknown
end
