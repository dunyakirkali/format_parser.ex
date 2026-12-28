defmodule FormatParser.Audio.AIFFMetadata do
  @moduledoc """
  AIFF/AIFF-C standard metadata and common disk-format extensions.
  Unknown payloads are preserved as bounded prefixes, not interpreted.
  """
  alias FormatParser.Audio.ID3

  @raw_limit 65_536
  @structured_limit 1_048_576
  @record_limit 4096
  @mac_epoch 2_082_844_800

  @codecs %{
    "NONE" => :pcm_signed_big,
    "twos" => :pcm_signed_big,
    "sowt" => :pcm_signed_little,
    "raw " => :pcm_unsigned,
    "in24" => :pcm_signed_big,
    "in32" => :pcm_signed_big,
    "fl32" => :float32_big,
    "FL32" => :float32_big,
    "fl64" => :float64_big,
    "FL64" => :float64_big,
    "alaw" => :alaw,
    "ALAW" => :alaw,
    "ulaw" => :mulaw,
    "ULAW" => :mulaw,
    "ima4" => :ima_adpcm,
    "MAC3" => :mace3,
    "MAC6" => :mace6,
    "ACE2" => :ace2,
    "ACE8" => :ace8,
    "GSM " => :gsm,
    "agsm" => :gsm,
    "G722" => :g722,
    "G726" => :g726,
    "dvi " => :dvi_adpcm,
    "Qclp" => :qcelp,
    "QDMC" => :qdesign,
    "QDM2" => :qdesign2,
    "alac" => :alac,
    "aac " => :aac,
    "mp4a" => :aac,
    "mp3 " => :mp3
  }

  @doc "Bounds how much work is spent decoding a chunk."
  @spec cost(binary(), binary()) :: non_neg_integer()
  def cost("SSND", data), do: min(byte_size(data), 8)

  def cost(id, data) when id in ["MARK", "COMT", "SAXL", "CHAN", "PEAK", "ID3 "],
    do: min(byte_size(data), @structured_limit)

  def cost(_, data), do: min(byte_size(data), @raw_limit + 4)

  @doc "Decodes a chunk into a value, warnings and consumed record count."
  @spec parse(map(), binary(), binary(), non_neg_integer()) ::
          {map() | nil, [atom()], non_neg_integer()}
  def parse(%{id: "COMM"}, data, kind, _), do: common(data, kind)
  def parse(%{id: "SSND"} = entry, data, _, _), do: sound_data(entry, data)

  def parse(%{id: "FVER"}, <<timestamp::32, extra::binary>>, _, _) do
    {%{
       timestamp: timestamp,
       datetime: mac_time(timestamp),
       version_1: timestamp == 0xA2805140,
       extra: raw(extra)
     }, if(timestamp == 0xA2805140, do: [], else: [:unknown_aifc_version]), 0}
  end

  def parse(%{id: id}, data, _, _) when id in ["NAME", "AUTH", "(c) ", "ANNO"] do
    value = raw(data)
    {Map.merge(value, %{text: text(value.data)}), [], 0}
  end

  def parse(%{id: "INST"}, data, _, _), do: instrument(data)

  def parse(%{id: "APPL"}, <<signature::binary-size(4), data::binary>>, _, _) do
    {Map.merge(raw(data), application_header(signature, data)), [], 0}
  end

  def parse(%{id: "AESD"}, data, _, _) do
    {raw(data), if(byte_size(data) == 24, do: [], else: [:invalid_aesd_size]), 0}
  end

  def parse(%{id: id}, data, _, _)
      when id in ["MARK", "COMT", "SAXL", "CHAN", "PEAK", "ID3 "] and
             byte_size(data) > @structured_limit,
      do: {nil, [:metadata_payload_limit], 0}

  def parse(%{id: "MARK"}, <<count::16, rest::binary>>, _, records),
    do: counted(rest, count, min(records, @record_limit), :markers, &marker/1)

  def parse(%{id: "COMT"}, <<count::16, rest::binary>>, _, records),
    do: counted(rest, count, min(records, @record_limit), :comments, &comment/1)

  def parse(%{id: "SAXL"}, <<count::16, rest::binary>>, _, records),
    do: counted(rest, count, min(records, @record_limit), :accelerators, &saxel/1)

  def parse(%{id: "PEAK"}, <<version::32, time::32, rest::binary>>, _, records) do
    count = div(byte_size(rest), 8)
    {value, issues, used} = counted(rest, count, min(records, @record_limit), :peaks, &peak/1)
    {Map.merge(value, %{version: version, timestamp: time}), issues, used}
  end

  def parse(%{id: "CHAN"}, <<layout::32, bitmap::32, count::32, rest::binary>>, _, records) do
    {value, issues, used} =
      counted(rest, count, min(records, @record_limit), :descriptions, &channel/1)

    {Map.merge(value, %{layout_tag: layout, channel_bitmap: bitmap}), issues, used}
  end

  def parse(%{id: "ID3 "}, data, _, _) do
    {tags, consumed} = ID3.leading(data)

    {%{tags: tags, parsed_bytes: consumed, data_size: byte_size(data), offset_space: :chunk_data},
     if(tags == [], do: [:invalid_embedded_id3], else: []), 0}
  end

  def parse(%{id: id}, data, _, _)
      when id in ["COMM", "SSND", "FVER", "INST", "MARK", "COMT", "SAXL", "PEAK", "CHAN", "APPL"],
      do: {raw(data), [:invalid_chunk_payload], 0}

  def parse(_, data, _, _), do: {raw(data), [], 0}

  defp common(<<channels::16, frames::32, bits::16, rate::binary-size(10), rest::binary>>, kind) do
    {decoded_rate, rate_parts} = extended_rate(rate)
    {compression, issues} = compression(kind, rest)

    value =
      Map.merge(compression, %{
        channels: if(channels > 0, do: channels),
        num_frames: frames,
        bits_per_sample: bits,
        sample_rate_hz: decoded_rate,
        sample_rate_extended: rate_parts
      })

    issues =
      issues
      |> flag(channels == 0, :invalid_channel_count)
      |> flag(bits == 0, :invalid_sample_size)
      |> flag(is_nil(decoded_rate) or decoded_rate <= 0, :invalid_sample_rate)

    {value, issues, 0}
  end

  defp common(_, _), do: {nil, [:invalid_common_chunk], 0}

  defp compression("AIFF", rest),
    do:
      {%{
         compression_type: "NONE",
         compression_name: nil,
         codec: :pcm_signed_big,
         extra: raw(rest)
       }, []}

  defp compression("AIFC", <<type::binary-size(4), rest::binary>>) do
    case pstring(rest) do
      {:ok, name, tail} -> {compression_value(type, name, tail), []}
      :error -> {compression_value(type, nil, rest), [:invalid_compression_name]}
    end
  end

  defp compression(_, _),
    do: {%{compression_type: nil, compression_name: nil, codec: nil}, [:missing_compression_type]}

  defp compression_value(type, name, rest) do
    value = %{
      compression_type: :binary.copy(type),
      compression_name: name,
      codec: Map.get(@codecs, type, :unknown),
      extra: raw(rest)
    }

    case type do
      <<"ms", format::16>> -> Map.merge(value, %{codec: :microsoft_acm, acm_format_tag: format})
      _ -> value
    end
  end

  defp application_header(signature, <<length, rest::binary>>)
       when signature in ["pdos", "stoc"] and length <= byte_size(rest) do
    %{signature: signature, application_name: text(binary_part(rest, 0, length))}
  end

  defp application_header(signature, _), do: %{signature: :binary.copy(signature)}

  defp extended_rate(<<sign::1, exponent::15, mantissa::64>>) do
    parts = %{sign: sign, exponent: exponent, mantissa: mantissa}

    rate =
      cond do
        sign == 1 ->
          nil

        exponent == 0 and mantissa == 0 ->
          0

        exponent in 15_483..17_283 and mantissa >= 0x8000000000000000 ->
          value = mantissa / 0x8000000000000000 * :math.pow(2.0, exponent - 16_383)

          if value <= 9_007_199_254_740_992 and trunc(value) == value,
            do: trunc(value),
            else: value

        true ->
          nil
      end

    {rate, parts}
  end

  defp sound_data(entry, <<offset::32, block_size::32, data::binary>>) do
    declared = max(entry.size - 8 - offset, 0)
    available = max(byte_size(data) - offset, 0)
    complete = entry.complete and offset <= byte_size(data)

    {%{
       offset: offset,
       block_size: block_size,
       sample_data_offset: entry.data_offset + 8 + offset,
       data_size: declared,
       available_data_size: available,
       complete: complete
     }, if(offset > byte_size(data), do: [:invalid_or_truncated_sound_offset], else: []), 0}
  end

  defp sound_data(_, _), do: {nil, [:invalid_sound_data_header], 0}

  defp instrument(
         <<base, detune::signed-8, low, high, low_velocity, high_velocity, gain::signed-16,
           sustain::binary-size(6), release::binary-size(6), extra::binary>>
       ) do
    {%{
       base_note: base,
       detune_cents: detune,
       low_note: low,
       high_note: high,
       low_velocity: low_velocity,
       high_velocity: high_velocity,
       gain_db: gain,
       sustain_loop: loop(sustain),
       release_loop: loop(release),
       extra: raw(extra)
     }, [], 0}
  end

  defp instrument(_), do: {nil, [:invalid_instrument_chunk], 0}

  defp loop(<<mode::16, begin_marker::signed-16, end_marker::signed-16>>),
    do: %{
      play_mode: mode,
      mode: Map.get(%{0 => :none, 1 => :forward, 2 => :forward_backward}, mode, :unknown),
      begin_marker_id: begin_marker,
      end_marker_id: end_marker
    }

  defp counted(data, count, limit, key, decoder) do
    {entries, issues} = records(data, count, limit, decoder, [])
    {%{key => entries, count: count, complete: issues == []}, issues, length(entries)}
  end

  defp records(rest, 0, _, _, acc),
    do: {Enum.reverse(acc), if(rest == <<>>, do: [], else: [:trailing_record_bytes])}

  defp records(_, _, 0, _, acc), do: {Enum.reverse(acc), [:metadata_record_limit]}

  defp records(data, count, limit, decoder, acc) do
    case decoder.(data) do
      {:ok, entry, rest} -> records(rest, count - 1, limit - 1, decoder, [entry | acc])
      :error -> {Enum.reverse(acc), [:truncated_metadata_record]}
    end
  end

  defp marker(<<id::signed-16, position::32, rest::binary>>) do
    case pstring(rest) do
      {:ok, name, tail} -> {:ok, %{id: id, position: position, name: name}, tail}
      :error -> :error
    end
  end

  defp marker(_), do: :error

  defp comment(<<time::32, marker::signed-16, count::16, rest::binary>>) do
    case padded_bytes(rest, count) do
      {:ok, bytes, tail} ->
        {:ok,
         %{
           timestamp: time,
           datetime: mac_time(time),
           marker_id: marker,
           text: text(bytes),
           data: :binary.copy(bytes)
         }, tail}

      :error ->
        :error
    end
  end

  defp comment(_), do: :error

  defp saxel(<<marker::signed-16, count::16, rest::binary>>) do
    case padded_bytes(rest, count) do
      {:ok, bytes, tail} -> {:ok, Map.put(raw(bytes), :marker_id, marker), tail}
      :error -> :error
    end
  end

  defp saxel(_), do: :error

  defp peak(<<bits::32, position::32, rest::binary>>),
    do: {:ok, %{value: float32(bits), value_bits: bits, position: position}, rest}

  defp peak(_), do: :error

  defp channel(<<label::32, flags::32, a::32, b::32, c::32, rest::binary>>),
    do:
      {:ok,
       %{
         label: label,
         flags: flags,
         coordinates: Enum.map([a, b, c], &float32/1),
         coordinate_bits: [a, b, c]
       }, rest}

  defp channel(_), do: :error

  defp float32(bits) do
    case <<bits::32>> do
      <<value::float-32>> -> value
      _ -> nil
    end
  end

  defp pstring(<<count, rest::binary>>) do
    pad = rem(count + 1, 2)

    if byte_size(rest) >= count + pad do
      bytes = binary_part(rest, 0, count)
      {:ok, text(bytes), binary_part(rest, count + pad, byte_size(rest) - count - pad)}
    else
      :error
    end
  end

  defp pstring(_), do: :error

  defp padded_bytes(data, count) do
    length = count + rem(count, 2)

    if byte_size(data) >= length,
      do: {:ok, binary_part(data, 0, count), binary_part(data, length, byte_size(data) - length)},
      else: :error
  end

  defp text(data) do
    if String.valid?(data),
      do: :binary.copy(data),
      else: :unicode.characters_to_binary(data, :latin1, :utf8)
  end

  defp mac_time(time), do: DateTime.from_unix!(time - @mac_epoch) |> DateTime.to_iso8601()

  defp raw(data) do
    size = min(byte_size(data), @raw_limit)

    %{
      data: :binary.copy(binary_part(data, 0, size)),
      data_size: byte_size(data),
      data_complete: size == byte_size(data)
    }
  end

  defp flag(issues, true, issue), do: [issue | issues]
  defp flag(issues, false, _), do: issues
end
