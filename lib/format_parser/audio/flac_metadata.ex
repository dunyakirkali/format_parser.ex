defmodule FormatParser.Audio.FLACMetadata do
  @moduledoc """
  Decodes file-level FLAC block payloads. Application and reserved payloads
  retain a bounded prefix. Pictures expose their declared properties and
  payload locations without decoding images or resolving linked URIs.
  """

  @raw_limit 65_536
  @structured_limit 1_048_576
  @entry_limit 4096

  @kinds [:streaminfo, :padding, :application, :seektable, :vorbis_comment, :cuesheet, :picture]
  @picture_types [
    :other,
    :file_icon,
    :other_file_icon,
    :front_cover,
    :back_cover,
    :liner_notes,
    :media_label,
    :lead_artist,
    :artist,
    :conductor,
    :band,
    :composer,
    :lyricist,
    :recording_location,
    :during_recording,
    :during_performance,
    :screen_capture,
    :bright_colored_fish,
    :illustration,
    :artist_logotype,
    :publisher_logotype
  ]

  @doc "Maps numeric block identifiers to known metadata kinds."
  @spec kind(non_neg_integer()) :: atom()
  def kind(127), do: :forbidden
  def kind(type), do: Enum.at(@kinds, type, :reserved)

  @doc "Returns a conservative byte budget for decoding a payload."
  @spec decode_cost(non_neg_integer(), binary()) :: non_neg_integer()
  def decode_cost(1, _), do: 0

  def decode_cost(6, data), do: min(byte_size(data), 3 * @raw_limit + 32)

  def decode_cost(type, data) when type == 2 or type >= 7,
    do: min(byte_size(data), @raw_limit + 4)

  def decode_cost(_, data), do: min(byte_size(data), @structured_limit)

  @doc "Decodes a complete block, returning value, warnings and consumed record count."
  @spec parse(non_neg_integer(), binary(), non_neg_integer(), non_neg_integer()) ::
          {map() | nil, [atom()], non_neg_integer()}
  def parse(0, data, _, _), do: streaminfo(data)
  def parse(1, data, _, _), do: {%{padding_bytes: byte_size(data)}, [], 0}

  def parse(2, <<id::binary-size(4), payload::binary>>, _, _) do
    {Map.merge(%{application_id: :binary.copy(id)}, raw(payload)), [], 0}
  end

  def parse(2, _, _, _), do: {nil, [:invalid_application], 0}

  def parse(type, data, _, _) when type in [3, 4, 5] and byte_size(data) > @structured_limit,
    do: {nil, [:metadata_payload_limit], 0}

  def parse(3, data, _, records), do: seektable(data, min(records, @entry_limit))
  def parse(4, data, _, records), do: parse_comments(data, :flac, records)
  def parse(5, data, _, records), do: cuesheet(data, min(records, @entry_limit))
  def parse(6, data, offset, _), do: picture(data, offset)
  def parse(127, data, _, _), do: {raw(data), [:forbidden_block_type], 0}
  def parse(_, data, _, _), do: {raw(data), [], 0}

  defp streaminfo(
         <<min_block::16, max_block::16, min_frame::24, max_frame::24, rate::20, channels::3,
           bits::5, samples::36, md5::binary-size(16)>>
       ) do
    value = %{
      min_block_size: min_block,
      max_block_size: max_block,
      min_frame_size: known(min_frame),
      max_frame_size: known(max_frame),
      sample_rate_hz: rate,
      channels: channels + 1,
      bits_per_sample: bits + 1,
      total_samples: known(samples),
      duration_seconds: if(rate > 0 and samples > 0, do: samples / rate),
      audio_md5: if(md5 != <<0::128>>, do: Base.encode16(md5, case: :lower))
    }

    issues =
      []
      |> flag(min_block < 16 or max_block < min_block, :invalid_block_size)
      |> flag(min_frame > 0 and max_frame > 0 and min_frame > max_frame, :invalid_frame_size)
      |> flag(bits + 1 < 4, :invalid_bit_depth)

    {value, issues, 0}
  end

  defp streaminfo(_), do: {nil, [:invalid_streaminfo_size], 0}

  defp seektable(data, limit) do
    count = div(byte_size(data), 18)
    take = min(count, limit)
    prefix = binary_part(data, 0, take * 18)

    points =
      for <<sample::64, offset::64, samples::16 <- prefix>> do
        %{
          sample_number: sample,
          stream_offset: offset,
          frame_samples: samples,
          placeholder: sample == 0xFFFFFFFFFFFFFFFF
        }
      end

    issues =
      []
      |> flag(rem(byte_size(data), 18) != 0, :invalid_seektable_size)
      |> flag(take < count, :metadata_record_limit)

    {%{point_count: count, points: points, complete: issues == []}, issues, take}
  end

  @doc "Reads shared Vorbis-style comments with codec-specific trailing framing."
  @spec parse_comments(binary(), :flac | :vorbis | :opus, non_neg_integer()) ::
          {map() | nil, [atom()], non_neg_integer()}
  def parse_comments(data, _, _) when byte_size(data) > @structured_limit,
    do: {nil, [:metadata_payload_limit], 0}

  def parse_comments(data, mode, records) do
    limit = min(records, @entry_limit)

    case length_prefixed(data, :little, @structured_limit) do
      {:ok, vendor, <<count::little-32, rest::binary>>} ->
        {fields, remainder, issues} = read_comments(rest, count, limit, [])
        issues = flag(issues, not String.valid?(vendor), :invalid_vendor_utf8)

        {trailing, issues} = comment_trailer(mode, remainder, length(fields) == count, issues)
        issues = flag(issues, Enum.any?(fields, &(not &1.valid)), :invalid_comment_field)

        value = %{
          vendor: :binary.copy(vendor),
          field_count: count,
          fields: fields,
          complete: issues == []
        }

        {Map.merge(value, trailing), issues, length(fields)}

      _ ->
        {nil, [:invalid_vorbis_comment_header], 0}
    end
  end

  defp comment_trailer(_, _, false, issues), do: {%{}, issues}

  defp comment_trailer(:flac, rest, true, issues),
    do: {%{}, flag(issues, rest != <<>>, :trailing_comment_data)}

  defp comment_trailer(:vorbis, <<byte>>, true, issues),
    do:
      {%{framing_bit: Bitwise.band(byte, 1) == 1},
       flag(issues, Bitwise.band(byte, 1) != 1, :invalid_comment_framing)}

  defp comment_trailer(:vorbis, _, true, issues), do: {%{}, [:invalid_comment_framing | issues]}
  defp comment_trailer(:opus, rest, true, issues), do: {%{trailing: raw(rest)}, issues}

  defp read_comments(rest, 0, _, acc), do: {Enum.reverse(acc), rest, []}
  defp read_comments(rest, _, 0, acc), do: {Enum.reverse(acc), rest, [:metadata_record_limit]}

  defp read_comments(data, count, limit, acc) do
    case length_prefixed(data, :little, @structured_limit) do
      {:ok, field, rest} ->
        read_comments(rest, count - 1, limit - 1, [comment(field) | acc])

      :error ->
        {Enum.reverse(acc), data, [:truncated_vorbis_comment]}
    end
  end

  defp comment(field) do
    case :binary.split(field, "=") do
      [name, value] when byte_size(name) > 0 ->
        if printable_ascii?(name) and String.valid?(value) do
          name = :binary.copy(name)
          value = :binary.copy(value)
          normalized = String.upcase(name)

          %{name: name, key: normalized, value: value, valid: true}
          |> channel_mask(normalized, value)
        else
          %{raw: :binary.copy(field), valid: false}
        end

      _ ->
        %{raw: :binary.copy(field), valid: false}
    end
  end

  defp channel_mask(field, "WAVEFORMATEXTENSIBLE_CHANNEL_MASK", <<"0x", hex::binary>>)
       when byte_size(hex) in 1..8 do
    case Integer.parse(hex, 16) do
      {mask, ""} when mask >= 0 -> Map.put(field, :channel_mask, mask)
      _ -> field
    end
  end

  defp channel_mask(field, _, _), do: field

  defp cuesheet(
         <<catalog::binary-size(128), lead_in::64, cd::1, _reserved::size(2071), count::8,
           rest::binary>>,
         limit
       ) do
    {tracks, remainder, issues, used} = tracks(rest, count, limit, [], 0)

    issues =
      issues
      |> flag(count == 0, :missing_cuesheet_tracks)
      |> flag(issues == [] and remainder != <<>>, :trailing_cuesheet_data)

    {%{
       media_catalog_number: cstring(catalog),
       lead_in_samples: lead_in,
       compact_disc: cd == 1,
       track_count: count,
       tracks: tracks,
       complete: issues == []
     }, issues, used}
  end

  defp cuesheet(_, _), do: {nil, [:invalid_cuesheet_header], 0}

  defp tracks(rest, 0, _, acc, used), do: {Enum.reverse(acc), rest, [], used}

  defp tracks(rest, _, 0, acc, used),
    do: {Enum.reverse(acc), rest, [:metadata_record_limit], used}

  defp tracks(
         <<offset::64, number::8, isrc::binary-size(12), non_audio::1, pre_emphasis::1,
           _reserved::size(110), count::8, rest::binary>>,
         remaining,
         limit,
         acc,
         used
       ) do
    available = div(byte_size(rest), 12)
    take = min(count, min(available, limit - 1))
    prefix = binary_part(rest, 0, take * 12)

    indices =
      for <<sample::64, index::8, _::24 <- prefix>>, do: %{offset_samples: sample, number: index}

    track = %{
      offset_samples: offset,
      number: number,
      isrc: cstring(isrc),
      audio: non_audio == 0,
      pre_emphasis: pre_emphasis == 1,
      index_count: count,
      indices: indices,
      complete: take == count
    }

    tail = binary_part(rest, take * 12, byte_size(rest) - take * 12)
    acc = [track | acc]
    used = used + take + 1

    cond do
      take == count ->
        tracks(tail, remaining - 1, limit - take - 1, acc, used)

      take < count and take == limit - 1 ->
        {Enum.reverse(acc), tail, [:metadata_record_limit], used}

      true ->
        {Enum.reverse(acc), tail, [:truncated_cuesheet_indices], used}
    end
  end

  defp tracks(rest, _, _, acc, used),
    do: {Enum.reverse(acc), rest, [:truncated_cuesheet_track], used}

  defp picture(<<type::32, rest::binary>> = data, offset) do
    with {:ok, mime, after_mime} <- length_prefixed(rest, :big, @raw_limit),
         {:ok, description,
          <<width::32, height::32, depth::32, colors::32, size::32, payload::binary>>} <-
           length_prefixed(after_mime, :big, @raw_limit) do
      available = min(size, byte_size(payload))
      data_offset = offset + byte_size(data) - byte_size(payload)

      issues =
        []
        |> flag(size != byte_size(payload), :picture_size_mismatch)
        |> flag(
          not printable_ascii?(mime) or not String.valid?(description),
          :invalid_picture_text
        )

      value = %{
        picture_type: type,
        picture_kind: Enum.at(@picture_types, type, :reserved),
        mime_type: :binary.copy(mime),
        description: :binary.copy(description),
        width: width,
        height: height,
        color_depth: depth,
        indexed_colors: colors,
        data_offset: data_offset,
        data_size: size,
        available_data_size: available,
        complete: size == byte_size(payload),
        linked: mime == "-->"
      }

      {value, issues} = picture_uri(value, payload, available, issues)
      {value, issues, 0}
    else
      _ -> {nil, [:invalid_picture_header], 0}
    end
  end

  defp picture(_, _), do: {nil, [:invalid_picture_header], 0}

  defp picture_uri(%{linked: true} = value, payload, available, issues) do
    size = min(available, @raw_limit)
    uri = :binary.copy(binary_part(payload, 0, size))
    {Map.put(value, :uri, uri), flag(issues, size < available, :picture_uri_limit)}
  end

  defp picture_uri(value, _, _, issues), do: {value, issues}

  defp length_prefixed(<<size::little-32, rest::binary>>, :little, limit),
    do: take_bytes(rest, size, limit)

  defp length_prefixed(<<size::32, rest::binary>>, :big, limit),
    do: take_bytes(rest, size, limit)

  defp length_prefixed(_, _, _), do: :error

  defp take_bytes(rest, size, limit) when size <= byte_size(rest) and size <= limit do
    {:ok, binary_part(rest, 0, size), binary_part(rest, size, byte_size(rest) - size)}
  end

  defp take_bytes(_, _, _), do: :error

  defp raw(data) do
    size = min(byte_size(data), @raw_limit)

    %{
      data: :binary.copy(binary_part(data, 0, size)),
      data_size: byte_size(data),
      data_complete: size == byte_size(data)
    }
  end

  defp printable_ascii?(<<>>), do: true
  defp printable_ascii?(<<byte, rest::binary>>) when byte in 32..126, do: printable_ascii?(rest)
  defp printable_ascii?(_), do: false
  defp cstring(data), do: data |> :binary.split(<<0>>) |> hd() |> :binary.copy()
  defp known(0), do: nil
  defp known(value), do: value
  defp flag(issues, true, issue), do: issues ++ [issue]
  defp flag(issues, false, _), do: issues
end
