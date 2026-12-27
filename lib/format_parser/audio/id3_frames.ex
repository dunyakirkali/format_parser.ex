defmodule FormatParser.Audio.ID3Frames do
  @moduledoc """
  Decodes ID3v2 frame directories, flags and common structured frame payloads.
  Unknown or unsupported frames retain bounded raw data.
  """
  import Bitwise
  alias FormatParser.Audio.ID3Text, as: Text

  @raw_limit 65_536
  @frame_limit 4096
  @nested_limit 128

  @aliases %{
    "TT2" => "TIT2",
    "TT1" => "TIT1",
    "TT3" => "TIT3",
    "TP1" => "TPE1",
    "TP2" => "TPE2",
    "TP3" => "TPE3",
    "TP4" => "TPE4",
    "TAL" => "TALB",
    "TRK" => "TRCK",
    "TPA" => "TPOS",
    "TYE" => "TYER",
    "TDA" => "TDAT",
    "TIM" => "TIME",
    "TCO" => "TCON",
    "TCM" => "TCOM",
    "TXT" => "TEXT",
    "TLA" => "TLAN",
    "TLE" => "TLEN",
    "TBP" => "TBPM",
    "TEN" => "TENC",
    "TSS" => "TSSE",
    "TXX" => "TXXX",
    "WXX" => "WXXX",
    "COM" => "COMM",
    "ULT" => "USLT",
    "SLT" => "SYLT",
    "PIC" => "APIC",
    "UFI" => "UFID",
    "POP" => "POPM",
    "CNT" => "PCNT",
    "GEO" => "GEOB",
    "ETC" => "ETCO",
    "BUF" => "RBUF",
    "MCI" => "MCDI",
    "MLL" => "MLLT",
    "REV" => "RVRB",
    "RVA" => "RVAD",
    "EQU" => "EQUA",
    "IPL" => "IPLS",
    "WAF" => "WOAF",
    "WAR" => "WOAR",
    "WAS" => "WOAS",
    "WCM" => "WCOM",
    "WCP" => "WCOP",
    "WPB" => "WPUB",
    "TCR" => "TCOP",
    "TMT" => "TMED",
    "TFT" => "TFLT",
    "TRC" => "TSRC",
    "TPB" => "TPUB",
    "TOT" => "TOAL",
    "TOA" => "TOPE",
    "TOF" => "TOFN",
    "TOR" => "TORY",
    "TOL" => "TOLY",
    "TKE" => "TKEY",
    "TRD" => "TRDA",
    "TSI" => "TSIZ",
    "TDT" => "TDLY",
    "TBT" => "TBPM"
  }

  @picture_kinds [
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

  @doc "Reads frames with relative offsets in the supplied tag body."
  @spec parse(binary(), 2 | 3 | 4, non_neg_integer(), boolean()) ::
          {list(), list(), non_neg_integer()}
  def parse(data, version, offset, unsynchronised),
    do: frames(data, version, offset, unsynchronised, 0, @frame_limit, [])

  defp frames(<<>>, _, _, _, _, _, acc), do: {Enum.reverse(acc), [], 0}

  defp frames(<<0, _::binary>> = data, _, _, _, _, _, acc),
    do: {Enum.reverse(acc), [], byte_size(data)}

  defp frames(_, _, offset, _, _, 0, acc),
    do: {Enum.reverse(acc), [{:id3_frame_limit, offset}], 0}

  defp frames(data, version, offset, unsync, depth, left, acc) do
    case frame_header(data, version) do
      {:ok, id, size, flags, header_size, rest} ->
        available = min(size, byte_size(rest))
        payload = binary_part(rest, 0, available)

        frame = %{
          id: id,
          canonical_id: Map.get(@aliases, id, id),
          offset: offset,
          data_offset: offset + header_size,
          size: size,
          available_size: available,
          complete: available == size,
          flags: flags
        }

        if available == size do
          value = decode_frame(frame, payload, version, unsync, depth)
          tail = binary_part(rest, size, byte_size(rest) - size)

          frames(tail, version, offset + header_size + size, unsync, depth, left - 1, [
            value | acc
          ])
        else
          frame = Map.merge(frame, %{value: raw(payload), warnings: [:truncated_id3_frame]})
          {Enum.reverse([frame | acc]), [{:truncated_id3_frame, offset}], 0}
        end

      :error ->
        {Enum.reverse(acc), [{:invalid_id3_frame_header, offset}], 0}
    end
  end

  defp frame_header(<<id::binary-size(3), size::24, rest::binary>>, 2),
    do: validate_header(id, size, 0, 6, rest)

  defp frame_header(<<id::binary-size(4), size::32, flags::16, rest::binary>>, 3),
    do: validate_header(id, size, flags, 10, rest)

  defp frame_header(<<id::binary-size(4), size::binary-size(4), flags::16, rest::binary>>, 4),
    do: validate_header(id, Text.synchsafe(size), flags, 10, rest)

  defp frame_header(_, _), do: :error

  defp validate_header(id, size, flags, bytes, rest) do
    valid =
      is_integer(size) and Enum.all?(:binary.bin_to_list(id), &(&1 in ?A..?Z or &1 in ?0..?9))

    if valid, do: {:ok, id, size, flags, bytes, rest}, else: :error
  end

  defp decode_frame(frame, payload, version, unsync, depth) do
    flags = frame_flags(frame.flags, version, unsync)
    payload = if flags.unsynchronised, do: Text.unsync(payload), else: payload

    case extra_fields(payload, version, flags) do
      {:ok, data, extra} ->
        {value, warnings} =
          if flags.compressed or flags.encrypted do
            {raw(data), [:unsupported_frame_encoding]}
          else
            decode(frame.canonical_id, data, version, depth)
          end

        Map.merge(frame, %{
          flag_details: Map.merge(flags, extra),
          value: value,
          warnings: warnings
        })

      :error ->
        Map.merge(frame, %{
          flag_details: flags,
          value: raw(payload),
          warnings: [:invalid_frame_extra_fields]
        })
    end
  end

  defp frame_flags(flags, 3, _) do
    %{
      tag_alter_preservation: bit?(flags, 0x8000),
      file_alter_preservation: bit?(flags, 0x4000),
      read_only: bit?(flags, 0x2000),
      compressed: bit?(flags, 0x80),
      encrypted: bit?(flags, 0x40),
      grouped: bit?(flags, 0x20),
      unsynchronised: false,
      data_length_indicator: false
    }
  end

  defp frame_flags(flags, 4, unsync) do
    %{
      tag_alter_preservation: bit?(flags, 0x4000),
      file_alter_preservation: bit?(flags, 0x2000),
      read_only: bit?(flags, 0x1000),
      compressed: bit?(flags, 8),
      encrypted: bit?(flags, 4),
      grouped: bit?(flags, 0x40),
      unsynchronised: unsync or bit?(flags, 2),
      data_length_indicator: bit?(flags, 1)
    }
  end

  defp frame_flags(_, 2, _),
    do: %{
      compressed: false,
      encrypted: false,
      grouped: false,
      unsynchronised: false,
      data_length_indicator: false
    }

  defp extra_fields(data, 3, f),
    do:
      prefixes(
        data,
        [
          {f.compressed, :decompressed_size, 4, false},
          {f.encrypted, :encryption_method, 1, false},
          {f.grouped, :group_id, 1, false}
        ],
        %{}
      )

  defp extra_fields(data, 4, f),
    do:
      prefixes(
        data,
        [
          {f.grouped, :group_id, 1, false},
          {f.encrypted, :encryption_method, 1, false},
          {f.data_length_indicator, :data_length, 4, true}
        ],
        %{}
      )

  defp extra_fields(data, 2, _), do: {:ok, data, %{}}

  defp prefixes(data, [], acc), do: {:ok, data, acc}
  defp prefixes(data, [{false, _, _, _} | list], acc), do: prefixes(data, list, acc)

  defp prefixes(data, [{true, key, size, sync} | list], acc) when byte_size(data) >= size do
    bytes = binary_part(data, 0, size)
    value = if sync, do: Text.synchsafe(bytes), else: :binary.decode_unsigned(bytes)

    if is_nil(value),
      do: :error,
      else:
        prefixes(binary_part(data, size, byte_size(data) - size), list, Map.put(acc, key, value))
  end

  defp prefixes(_, _, _), do: :error

  defp decode("TXXX", <<encoding, data::binary>>, _, _) do
    with {:ok, description, rest, resolved} <- Text.terminated(data, encoding),
         values when is_list(values) <- Text.values(rest, resolved) do
      {%{encoding: encoding, description: description, text: values}, []}
    else
      _ -> malformed(data)
    end
  end

  defp decode(<<"T", _::binary>>, <<encoding, data::binary>>, _, _) do
    case Text.values(data, encoding) do
      nil -> malformed(data)
      values -> {%{encoding: encoding, text: values}, []}
    end
  end

  defp decode("IPLS", <<encoding, data::binary>>, _, _),
    do: decode("TIPL", <<encoding, data::binary>>, 3, 0)

  defp decode("WXXX", <<encoding, data::binary>>, _, _) do
    case Text.terminated(data, encoding) do
      {:ok, description, url, _} -> {%{description: description, url: Text.text(url, 0)}, []}
      _ -> malformed(data)
    end
  end

  defp decode(<<"W", _::binary>>, data, _, _), do: {%{url: Text.text(data, 0)}, []}

  defp decode(id, <<encoding, lang::binary-size(3), data::binary>>, _, _)
       when id in ["COMM", "USLT"] do
    case Text.terminated(data, encoding) do
      {:ok, description, text, resolved} ->
        {%{
           encoding: encoding,
           language: lang,
           description: description,
           text: Text.text(text, resolved)
         }, []}

      _ ->
        malformed(data)
    end
  end

  defp decode("USER", <<encoding, lang::binary-size(3), data::binary>>, _, _),
    do: {%{encoding: encoding, language: lang, text: Text.text(data, encoding)}, []}

  defp decode("APIC", <<encoding, format::binary-size(3), type, rest::binary>>, 2, _) do
    mime =
      case format do
        "PNG" -> "image/png"
        "JPG" -> "image/jpeg"
        "-->" -> "-->"
        _ -> format
      end

    picture(encoding, mime, type, rest)
  end

  defp decode("APIC", <<encoding, data::binary>>, _, _) do
    case :binary.split(data, <<0>>) do
      [mime, <<type, rest::binary>>] -> picture(encoding, mime, type, rest)
      _ -> malformed(data)
    end
  end

  defp decode("GEOB", <<encoding, data::binary>>, _, _) do
    with [mime, rest] <- :binary.split(data, <<0>>),
         {:ok, filename, desc, resolved} <- Text.terminated(rest, encoding),
         {:ok, description, object, _} <- Text.terminated(desc, resolved) do
      {Map.merge(raw(object), %{mime_type: mime, filename: filename, description: description}),
       []}
    else
      _ -> malformed(data)
    end
  end

  defp decode(id, data, _, _) when id in ["UFID", "PRIV", "ENCR", "GRID"] do
    case :binary.split(data, <<0>>) do
      [owner, payload] -> {Map.merge(raw(payload), %{owner: Text.text(owner, 0)}), []}
      _ -> malformed(data)
    end
  end

  defp decode("POPM", data, _, _) do
    case :binary.split(data, <<0>>) do
      [email, <<rating, count::binary>>] ->
        {%{email: Text.text(email, 0), rating: rating, play_count: counter(count)}, []}

      _ ->
        malformed(data)
    end
  end

  defp decode("PCNT", data, _, _), do: {%{play_count: counter(data)}, []}

  defp decode("ETCO", <<format, entries::binary>>, _, _) do
    count = min(div(byte_size(entries), 5), 1024)
    prefix = binary_part(entries, 0, count * 5)

    {%{
       timestamp_format: format,
       events: for(<<type, timestamp::32 <- prefix>>, do: %{type: type, timestamp: timestamp}),
       complete: byte_size(entries) == count * 5
     }, []}
  end

  defp decode(
         "SYLT",
         <<encoding, lang::binary-size(3), timestamp_format, content_type, data::binary>>,
         _,
         _
       ) do
    case Text.terminated(data, encoding) do
      {:ok, description, rest, resolved} ->
        {entries, complete} = timed_text(rest, resolved, 1024, [])

        {%{
           encoding: encoding,
           language: lang,
           timestamp_format: timestamp_format,
           content_type: content_type,
           description: description,
           entries: entries,
           complete: complete
         }, []}

      _ ->
        malformed(data)
    end
  end

  defp decode("RVA2", data, _, _) do
    case :binary.split(data, <<0>>) do
      [identification, rest] ->
        {channels, complete} = volume(rest, 1024, [])

        {%{identification: Text.text(identification, 0), channels: channels, complete: complete},
         []}

      _ ->
        malformed(data)
    end
  end

  defp decode("EQU2", <<interpolation, data::binary>>, _, _) do
    case :binary.split(data, <<0>>) do
      [identification, rest] ->
        count = min(div(byte_size(rest), 4), 1024)

        bands =
          for <<frequency::16, gain::signed-16 <- binary_part(rest, 0, count * 4)>>,
            do: %{frequency_hz: frequency / 2, gain_db: gain / 512}

        {%{
           interpolation: interpolation,
           identification: Text.text(identification, 0),
           bands: bands,
           complete: byte_size(rest) == count * 4
         }, []}

      _ ->
        malformed(data)
    end
  end

  defp decode("CHAP", data, version, depth) when depth < 1 do
    case :binary.split(data, <<0>>) do
      [id, <<start::32, finish::32, start_offset::32, end_offset::32, rest::binary>>] ->
        {nested, warnings, _} = frames(rest, version, 0, false, depth + 1, @nested_limit, [])

        {%{
           element_id: id,
           start_ms: start,
           end_ms: finish,
           start_offset: unknown_offset(start_offset),
           end_offset: unknown_offset(end_offset),
           subframes: nested,
           offset_space: :chapter_subframes
         }, warnings}

      _ ->
        malformed(data)
    end
  end

  defp decode("CTOC", data, version, depth) when depth < 1 do
    with [id, <<flags, count, rest::binary>>] <- :binary.split(data, <<0>>),
         {:ok, children, tail} <- child_ids(rest, count, []) do
      {nested, warnings, _} = frames(tail, version, 0, false, depth + 1, @nested_limit, [])

      {%{
         element_id: id,
         top_level: bit?(flags, 2),
         ordered: bit?(flags, 1),
         child_ids: children,
         subframes: nested,
         offset_space: :toc_subframes
       }, warnings}
    else
      _ -> malformed(data)
    end
  end

  defp decode("SEEK", <<offset::32>>, _, _), do: {%{minimum_offset: offset}, []}

  defp decode("RBUF", <<size::24, flags, rest::binary>>, _, _) do
    offset =
      case rest do
        <<n::32, _::binary>> -> n
        _ -> nil
      end

    {%{buffer_size: size, embedded_info: bit?(flags, 1), next_tag_offset: offset}, []}
  end

  defp decode("MCDI", data, _, _), do: {raw(data), []}
  defp decode(_, data, _, _), do: {raw(data), [:uninterpreted_frame]}

  defp picture(encoding, mime, type, data) do
    case Text.terminated(data, encoding) do
      {:ok, description, payload, _} ->
        {%{
           encoding: encoding,
           mime_type: mime,
           picture_type: type,
           picture_kind: Enum.at(@picture_kinds, type, :reserved),
           description: description,
           data_size: byte_size(payload),
           payload_offset_in_description: byte_size(data) - byte_size(payload),
           linked: mime == "-->",
           uri:
             if(mime == "-->",
               do: Text.text(binary_part(payload, 0, min(byte_size(payload), @raw_limit)), 0)
             )
         }, []}

      _ ->
        malformed(data)
    end
  end

  defp timed_text(<<>>, _, _, acc), do: {Enum.reverse(acc), true}
  defp timed_text(_, _, 0, acc), do: {Enum.reverse(acc), false}

  defp timed_text(data, encoding, left, acc) do
    case Text.terminated(data, encoding) do
      {:ok, text, <<time::32, rest::binary>>, resolved} ->
        timed_text(rest, resolved, left - 1, [%{text: text, timestamp: time} | acc])

      _ ->
        {Enum.reverse(acc), false}
    end
  end

  defp volume(<<>>, _, acc), do: {Enum.reverse(acc), true}
  defp volume(_, 0, acc), do: {Enum.reverse(acc), false}

  defp volume(<<type, gain::signed-16, bits, rest::binary>>, left, acc) do
    size = div(bits + 7, 8)

    if byte_size(rest) >= size do
      peak = binary_part(rest, 0, size)

      entry = %{
        channel_type: type,
        gain_db: gain / 512,
        peak_bits: bits,
        peak: :binary.copy(peak)
      }

      volume(binary_part(rest, size, byte_size(rest) - size), left - 1, [entry | acc])
    else
      {Enum.reverse(acc), false}
    end
  end

  defp volume(_, _, acc), do: {Enum.reverse(acc), false}

  defp child_ids(rest, 0, acc), do: {:ok, Enum.reverse(acc), rest}

  defp child_ids(data, n, acc) do
    case :binary.split(data, <<0>>) do
      [id, rest] -> child_ids(rest, n - 1, [:binary.copy(id) | acc])
      _ -> :error
    end
  end

  defp counter(<<>>), do: nil
  defp counter(data) when byte_size(data) <= 8, do: :binary.decode_unsigned(data)
  defp counter(data), do: raw(data)
  defp unknown_offset(0xFFFFFFFF), do: nil
  defp unknown_offset(n), do: n
  defp malformed(data), do: {raw(data), [:malformed_frame]}

  defp raw(data) do
    n = min(byte_size(data), @raw_limit)

    %{
      data: :binary.copy(binary_part(data, 0, n)),
      data_size: byte_size(data),
      data_complete: n == byte_size(data)
    }
  end

  defp bit?(flags, mask), do: band(flags, mask) != 0
end
