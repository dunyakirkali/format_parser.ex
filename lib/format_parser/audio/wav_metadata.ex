defmodule FormatParser.Audio.WAVMetadata do
  @moduledoc false
  import FormatParser.Audio.WAVChunks, only: [uint: 2]
  alias FormatParser.Audio.{WAVChunks, WAVFormat, WAVXML}

  @max_payload 1_048_576
  @max_metadata 8_388_608
  @max_records 4096

  @doc "Interprets bounded metadata chunks and retains their original order."
  @spec parse([map()], :little | :big) :: {[map()], [term()]}
  def parse(chunks, endian) do
    {entries, _, warnings} =
      Enum.reduce(chunks, {[], @max_metadata, []}, fn chunk, acc ->
        collect(chunk, endian, acc)
      end)

    {Enum.reverse(entries), Enum.reverse(warnings)}
  end

  defp collect(%{id: id} = chunk, _, {entries, budget, warnings})
       when id in ["data", "JUNK", "PAD ", "FLLR", "ds64"],
       do: {[inventory(chunk) | entries], budget, warnings}

  defp collect(
         %{id: "LIST", payload: <<"wavl", rest::binary>>} = chunk,
         endian,
         {entries, budget, warnings}
       ) do
    {nested, nested_warnings} = WAVChunks.list(rest, chunk.data_offset + 4, endian)

    value = %{
      type: "wavl",
      entries: Enum.map(nested, &wave_list_entry(&1, endian)),
      warnings: nested_warnings
    }

    cost = length(nested) * 64 + 64

    if cost <= budget do
      {[Map.put(inventory(chunk), :value, value) | entries], budget - cost, warnings}
    else
      {[inventory(chunk) | entries], budget,
       [{:metadata_payload_limit, chunk.id, chunk.offset} | warnings]}
    end
  end

  defp collect(%{id: "levl"} = chunk, endian, {entries, budget, warnings}) do
    size = min(chunk.available_size, 120)

    if size <= budget do
      raw = :binary.copy(binary_part(chunk.payload, 0, size))
      value = peak_envelope(raw, endian, chunk.available_size)

      {[Map.merge(inventory(chunk), %{header_raw: raw, value: value}) | entries], budget - size,
       warnings}
    else
      {[inventory(chunk) | entries], budget,
       [{:metadata_payload_limit, chunk.id, chunk.offset} | warnings]}
    end
  end

  defp collect(chunk, endian, {entries, budget, warnings}) do
    size = chunk.available_size

    if size <= @max_payload and size <= budget do
      raw = :binary.copy(chunk.payload)
      value = interpret(chunk.id, raw, endian, chunk.data_offset)
      entry = Map.merge(inventory(chunk), %{raw: raw, value: value})

      warning =
        if value == :invalid,
          do: [{:invalid_metadata_chunk, chunk.id, chunk.offset} | warnings],
          else: warnings

      {[entry | entries], budget - size, warning}
    else
      {[inventory(chunk) | entries], budget,
       [{:metadata_payload_limit, chunk.id, chunk.offset} | warnings]}
    end
  end

  defp inventory(chunk), do: Map.delete(chunk, :payload)

  defp interpret("fmt ", raw, endian, _), do: WAVFormat.parse(raw, endian) || :invalid

  defp interpret("fact", <<count::binary-size(4), _::binary>>, endian, _),
    do: %{sample_count: uint(count, endian)}

  defp interpret("fact", _, _, _), do: :invalid
  defp interpret("bext", raw, endian, _), do: broadcast(raw, endian)
  defp interpret("cue ", raw, endian, _), do: counted(raw, endian, 24, &cue/2)
  defp interpret("plst", raw, endian, _), do: counted(raw, endian, 12, &playlist/2)
  defp interpret("smpl", raw, endian, _), do: sampler(raw, endian)
  defp interpret("inst", raw, _, _), do: instrument(raw)
  defp interpret("chna", raw, endian, _), do: channels(raw, endian)
  defp interpret("LIST", raw, endian, offset), do: list(raw, endian, offset)
  defp interpret("CSET", raw, endian, _), do: charset(raw, endian)
  defp interpret("cart", raw, endian, _), do: cart(raw, endian)
  defp interpret("PEAK", raw, endian, _), do: peak(raw, endian)

  defp interpret(id, raw, _, _) when id in ["iXML", "axml", "_PMX", "XMP ", "aXML"],
    do: %{xml: raw}

  defp interpret(id, <<"ID3", major, minor, flags, a, b, c, d, _::binary>>, _, _)
       when id in ["id3 ", "ID3 "] and a < 128 and b < 128 and c < 128 and d < 128,
       do: %{
         version: {major, minor},
         flags: flags,
         tag_size: a * 2_097_152 + b * 16_384 + c * 128 + d
       }

  defp interpret(id, raw, endian, _) when id in ["bxml", "sxml"],
    do: WAVXML.parse(id, raw, endian)

  defp interpret("MD5 ", <<digest::binary-size(16)>>, _, _),
    do: %{md5: Base.encode16(digest, case: :lower)}

  defp interpret("DISP", <<kind::binary-size(4), rest::binary>>, endian, _) do
    kind = uint(kind, endian)
    %{clipboard_format: kind, text: if(kind == 1, do: text(rest))}
  end

  defp interpret(_, _, _, _), do: nil

  defp broadcast(
         <<description::binary-size(256), originator::binary-size(32), reference::binary-size(32),
           date::binary-size(10), time::binary-size(8), low::binary-size(4), high::binary-size(4),
           version::binary-size(2), umid::binary-size(64), loudness::binary-size(10),
           _reserved::binary-size(180), history::binary>>,
         endian
       ) do
    version = uint(version, endian)

    %{
      description: text(description),
      originator: text(originator),
      originator_reference: text(reference),
      origination_date: text(date),
      origination_time: text(time),
      time_reference: uint(low, endian) + uint(high, endian) * 4_294_967_296,
      version: version,
      umid: if(version >= 1, do: umid),
      loudness: if(version >= 2, do: loudness_values(loudness, endian)),
      coding_history: text(history)
    }
  end

  defp broadcast(_, _), do: :invalid

  defp loudness_values(raw, endian) do
    keys = [
      :integrated_lufs,
      :range_lu,
      :max_true_peak_dbtp,
      :max_momentary_lufs,
      :max_short_term_lufs
    ]

    values = for <<v::binary-size(2) <- raw>>, do: signed_loudness(uint(v, endian))
    map = Map.new(Enum.zip(keys, values))
    if is_number(map.range_lu) and map.range_lu < 0, do: %{map | range_lu: nil}, else: map
  end

  defp signed_loudness(v) when v >= 0x8000, do: signed_loudness(v - 0x10000)
  defp signed_loudness(v) when v in -9999..9999, do: v / 100
  defp signed_loudness(_), do: nil

  defp counted(<<count::binary-size(4), rest::binary>>, endian, width, decoder) do
    count = uint(count, endian)
    records = min(min(count, div(byte_size(rest), width)), @max_records)
    bytes = binary_part(rest, 0, records * width)

    %{
      declared_count: count,
      complete: records == count,
      records: for(<<entry::binary-size(^width) <- bytes>>, do: decoder.(entry, endian))
    }
  end

  defp counted(_, _, _, _), do: :invalid

  defp cue(
         <<id::binary-size(4), pos::binary-size(4), chunk::binary-size(4), tail::binary>>,
         endian
       ) do
    %{cue_id: uint(id, endian), position: uint(pos, endian), data_chunk_id: chunk}
    |> Map.merge(words(tail, [:chunk_start, :block_start, :sample_offset], endian))
  end

  defp playlist(raw, endian), do: words(raw, [:cue_id, :sample_length, :loops], endian)

  defp sampler(
         <<header::binary-size(28), count::binary-size(4), bytes::binary-size(4), rest::binary>>,
         endian
       ) do
    loop_count = uint(count, endian)
    loops = counted(count <> rest, endian, 24, &sample_loop/2)
    offset = loop_count * 24
    data_size = uint(bytes, endian)

    data =
      if offset <= byte_size(rest),
        do: binary_part(rest, offset, min(data_size, byte_size(rest) - offset)),
        else: <<>>

    Map.merge(
      words(
        header,
        [
          :manufacturer,
          :product,
          :sample_period_ns,
          :midi_unity_note,
          :midi_pitch_fraction,
          :smpte_format,
          :smpte_offset
        ],
        endian
      ),
      %{
        loops: loops,
        sampler_data_size: data_size,
        sampler_data: data,
        sampler_data_complete: byte_size(data) == data_size and offset <= byte_size(rest)
      }
    )
  end

  defp sampler(_, _), do: :invalid

  defp sample_loop(raw, endian),
    do: words(raw, [:cue_id, :type, :start_sample, :end_sample, :fraction, :play_count], endian)

  defp instrument(
         <<note, fine::signed-8, gain::signed-8, low, high, low_velocity, high_velocity,
           _::binary>>
       ),
       do: %{
         unshifted_note: note,
         fine_tune_cents: fine,
         gain_db: gain,
         low_note: low,
         high_note: high,
         low_velocity: low_velocity,
         high_velocity: high_velocity
       }

  defp instrument(_), do: :invalid

  defp channels(<<tracks::binary-size(2), uids::binary-size(2), rest::binary>>, endian) do
    slots = min(div(byte_size(rest), 40), @max_records)

    records =
      for <<track::binary-size(2), uid::binary-size(12), ref::binary-size(14),
            pack::binary-size(11), _pad <- binary_part(rest, 0, slots * 40)>>,
          do: %{
            track_index: uint(track, endian),
            uid: text(uid),
            track_reference: text(ref),
            pack_reference: text(pack)
          }

    %{
      num_tracks: uint(tracks, endian),
      num_uids: uint(uids, endian),
      entries: records,
      complete:
        slots * 40 == byte_size(rest) and
          Enum.count(records, &(&1.track_index != 0)) == uint(uids, endian)
    }
  end

  defp channels(_, _), do: :invalid

  defp list(<<type::binary-size(4), rest::binary>>, endian, offset) do
    {chunks, warnings} = WAVChunks.list(rest, offset + 4, endian)
    %{type: type, entries: Enum.map(chunks, &list_entry(&1, type, endian)), warnings: warnings}
  end

  defp list(_, _, _), do: :invalid

  defp list_entry(chunk, "INFO", _),
    do: Map.merge(inventory(chunk), %{text: text(chunk.payload), raw: chunk.payload})

  defp list_entry(chunk, "adtl", endian),
    do:
      Map.merge(inventory(chunk), %{
        value: annotation(chunk.id, chunk.payload, endian),
        raw: chunk.payload
      })

  defp list_entry(chunk, _, _), do: Map.put(inventory(chunk), :raw, chunk.payload)

  defp annotation(id, <<cue::binary-size(4), rest::binary>>, endian) when id in ["labl", "note"],
    do: %{cue_id: uint(cue, endian), text: text(rest)}

  defp annotation(
         "ltxt",
         <<cue::binary-size(4), length::binary-size(4), purpose::binary-size(4),
           locale::binary-size(8), rest::binary>>,
         endian
       ) do
    %{
      cue_id: uint(cue, endian),
      sample_length: uint(length, endian),
      purpose: purpose,
      text: text(rest)
    }
    |> Map.merge(shorts(locale, [:country, :language, :dialect, :code_page], endian))
  end

  defp annotation("file", <<cue::binary-size(4), media::binary-size(4), rest::binary>>, endian),
    do: %{cue_id: uint(cue, endian), media_type: media, data: rest}

  defp annotation(_, _, _), do: nil

  defp wave_list_entry(
         %{id: "slnt", payload: <<samples::binary-size(4), _::binary>>} = chunk,
         endian
       ),
       do: Map.put(inventory(chunk), :sample_count, uint(samples, endian))

  defp wave_list_entry(chunk, _), do: inventory(chunk)

  defp charset(<<data::binary-size(8), _::binary>>, endian),
    do: shorts(data, [:code_page, :country, :language, :dialect], endian)

  defp charset(_, _), do: :invalid

  defp cart(
         <<version::binary-size(4), strings::binary-size(448), start_date::binary-size(10),
           start_time::binary-size(8), end_date::binary-size(10), end_time::binary-size(8),
           app::binary-size(64), app_version::binary-size(64), user::binary-size(64),
           level::binary-size(4), timers::binary-size(64), _reserved::binary-size(276),
           url::binary-size(1024), tail::binary>>,
         endian
       ) do
    names = [:title, :artist, :cut_id, :client_id, :category, :classification, :out_cue]
    fields = Map.new(Enum.zip(names, for(<<s::binary-size(64) <- strings>>, do: text(s))))

    Map.merge(fields, %{
      version: text(version),
      start_date: text(start_date),
      start_time: text(start_time),
      end_date: text(end_date),
      end_time: text(end_time),
      producer_application: text(app),
      producer_version: text(app_version),
      user_defined: text(user),
      level_reference: signed32(uint(level, endian)),
      post_timers:
        for(<<usage::binary-size(4), value::binary-size(4) <- timers>>,
          do: %{usage: usage, value: uint(value, endian)}
        ),
      url: text(url),
      tag_text: text(tail)
    })
  end

  defp cart(_, _), do: :invalid

  defp peak(<<version::binary-size(4), timestamp::binary-size(4), rest::binary>>, endian) do
    records =
      for <<value::binary-size(4),
            position::binary-size(4) <-
              binary_part(rest, 0, min(byte_size(rest), @max_records * 8))>>,
          do: %{
            value_bits: uint(value, endian),
            value: float32(uint(value, endian)),
            position: uint(position, endian)
          }

    %{
      version: uint(version, endian),
      timestamp: uint(timestamp, endian),
      peaks: records,
      complete: length(records) * 8 == byte_size(rest)
    }
  end

  defp peak(_, _), do: :invalid

  defp signed32(n) when n >= 0x80000000, do: n - 0x100000000
  defp signed32(n), do: n

  defp float32(n) do
    case <<n::32>> do
      <<value::float-32>> -> value
      _ -> nil
    end
  end

  defp peak_envelope(
         <<header::binary-size(32), timestamp::binary-size(28), _::binary-size(60)>>,
         endian,
         size
       ) do
    fields =
      words(
        header,
        [
          :version,
          :peak_format,
          :points_per_value,
          :block_size,
          :peak_channels,
          :peak_frames,
          :peak_of_peaks,
          :offset_to_peaks
        ],
        endian
      )

    offset = fields.offset_to_peaks - 8

    expected =
      fields.peak_format * fields.points_per_value * fields.peak_channels * fields.peak_frames

    Map.merge(fields, %{
      timestamp: text(timestamp),
      expected_peak_bytes: expected,
      peak_data_available: offset >= 120 and offset <= size and expected <= size - offset
    })
  end

  defp peak_envelope(_, _, _), do: :invalid

  defp words(raw, keys, endian),
    do: Map.new(Enum.zip(keys, for(<<v::binary-size(4) <- raw>>, do: uint(v, endian))))

  defp shorts(raw, keys, endian),
    do: Map.new(Enum.zip(keys, for(<<v::binary-size(2) <- raw>>, do: uint(v, endian))))

  defp text(raw), do: raw |> :binary.split(<<0>>) |> hd()
end
