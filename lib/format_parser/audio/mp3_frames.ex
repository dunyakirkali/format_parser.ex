defmodule FormatParser.Audio.MP3Frames do
  @moduledoc """
  Reads Layer III MPEG audio headers and bounded frame sequences without decoding audio.
  """
  import Bitwise

  @rates [44_100, 48_000, 32_000]
  @mpeg1 [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
  @mpeg2 [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
  @max_frames 1_000_000
  @max_search 65_536

  @doc "Reads an MPEG Layer III frame header."
  @spec header(binary()) :: map() | nil
  def header(
        <<0x7FF::11, version::2, 1::2, protection::1, bitrate_index::4, rate_index::2, padding::1,
          private::1, mode::2, mode_extension::2, copyright::1, original::1, emphasis::2,
          _::binary>>
      )
      when version != 1 and bitrate_index < 15 and rate_index < 3 and emphasis != 2 do
    {rate, bitrate, samples} = stream_properties(version, rate_index, bitrate_index)

    %{
      mpeg_version: %{3 => :"1", 2 => :"2", 0 => :"2.5"}[version],
      layer: 3,
      sample_rate_hz: rate,
      bitrate_kbps: if(bitrate > 0, do: bitrate),
      bitrate_index: bitrate_index,
      frame_size: if(bitrate > 0, do: div(samples * bitrate * 125, rate) + padding),
      samples_per_frame: samples,
      channels: if(mode == 3, do: 1, else: 2),
      channel_mode: Enum.at([:stereo, :joint_stereo, :dual_channel, :mono], mode),
      mode_extension: mode_extension,
      crc_present: protection == 0,
      padding: padding == 1,
      private: private == 1,
      copyright: copyright == 1,
      original: original == 1,
      emphasis: %{0 => :none, 1 => :fifty_fifteen_us, 3 => :ccitt_j17}[emphasis]
    }
  end

  def header(_), do: nil

  defp stream_properties(version, rate_index, bitrate_index) do
    rate = div(Enum.at(@rates, rate_index), Map.fetch!(%{3 => 1, 2 => 2, 0 => 4}, version))
    bitrate = Enum.at(if(version == 3, do: @mpeg1, else: @mpeg2), bitrate_index)
    {rate, bitrate, if(version == 3, do: 1152, else: 576)}
  end

  @doc "Finds a frame at or near the supplied audio start, corroborated by the next frame."
  @spec find(binary(), non_neg_integer(), non_neg_integer()) :: {non_neg_integer(), map()} | nil
  def find(file, start, stop) when start < stop do
    available = min(stop - start, @max_search)
    prefix = binary_part(file, start, available)
    search(prefix, file, start, stop)
  end

  def find(_, _, _), do: nil

  defp search(prefix, file, offset, stop) do
    case :binary.match(prefix, <<255>>) do
      {relative, 1} ->
        at = offset + relative
        candidate = header(binary_part(file, at, stop - at))

        if corroborated?(file, at, stop, candidate) do
          {at, candidate}
        else
          next = relative + 1
          search(binary_part(prefix, next, byte_size(prefix) - next), file, offset + next, stop)
        end

      :nomatch ->
        nil
    end
  end

  defp corroborated?(_, _, _, nil), do: false
  defp corroborated?(_, _, _, %{frame_size: nil}), do: false

  defp corroborated?(file, at, stop, %{frame_size: size} = first) when at + size <= stop do
    next = at + size
    next == stop or compatible?(first, header(binary_part(file, next, stop - next)))
  end

  defp corroborated?(_, _, _, _), do: false

  defp compatible?(
         %{mpeg_version: version, sample_rate_hz: rate},
         %{mpeg_version: version, sample_rate_hz: rate, frame_size: size}
       )
       when is_integer(size), do: true

  defp compatible?(_, _), do: false

  @doc "Counts contiguous complete frames and retains first-frame VBR metadata."
  @spec scan(binary(), non_neg_integer(), non_neg_integer(), map()) :: map()
  def scan(file, start, stop, first) do
    frame = binary_part(file, start, first.frame_size)
    vbr = vbr(frame, first)

    stats =
      walk(file, start, stop, first, %{
        frame_count: 0,
        sample_count: 0,
        audio_bytes: 0,
        bitrate_counts: %{},
        warnings: [],
        complete: false
      })

    stats = Map.merge(stats, %{first_frame: first, first_frame_offset: start, vbr: vbr})

    duration(stats, first, vbr)
  end

  defp walk(_, pos, pos, _, stats), do: %{stats | complete: true}

  defp walk(_, _, _, _, %{frame_count: @max_frames} = stats),
    do: %{stats | warnings: [:frame_limit]}

  defp walk(file, pos, stop, first, stats) do
    current = header(binary_part(file, pos, stop - pos))

    cond do
      not compatible?(first, current) ->
        %{stats | warnings: [{:unexpected_frame_header, pos}]}

      pos + current.frame_size > stop ->
        %{stats | warnings: [{:truncated_audio_frame, pos}]}

      true ->
        next = %{
          stats
          | frame_count: stats.frame_count + 1,
            sample_count: stats.sample_count + current.samples_per_frame,
            audio_bytes: stats.audio_bytes + current.frame_size,
            bitrate_counts: Map.update(stats.bitrate_counts, current.bitrate_kbps, 1, &(&1 + 1))
        }

        walk(file, pos + current.frame_size, stop, first, next)
    end
  end

  defp duration(stats, first, vbr) do
    declared = vbr[:frame_count]
    {samples, source} = duration_samples(stats, first, vbr, declared)
    seconds = if is_integer(samples), do: samples / first.sample_rate_hz

    Map.merge(stats, %{
      duration_seconds: seconds,
      gapless_duration_seconds: gapless(samples, first.sample_rate_hz, vbr),
      duration_source: source,
      declared_frame_count: declared,
      average_bitrate_bps: average_bitrate(seconds, vbr, stats),
      variable_bitrate: variable_bitrate?(vbr, stats)
    })
  end

  defp duration_samples(_, first, vbr, declared) when is_integer(declared) and declared > 0,
    do: {declared * first.samples_per_frame, vbr.kind}

  defp duration_samples(%{complete: true, sample_count: samples}, _, _, _),
    do: {samples, :frame_scan}

  defp duration_samples(_, _, _, _), do: {nil, nil}

  defp gapless(samples, rate, %{lame: %{encoder_delay: delay, encoder_padding: padding}})
       when is_integer(samples) and samples >= delay + padding,
       do: (samples - delay - padding) / rate

  defp gapless(_, _, _), do: nil

  defp average_bitrate(seconds, vbr, stats) when is_number(seconds) and seconds > 0,
    do: (vbr[:byte_count] || stats.audio_bytes) * 8 / seconds

  defp average_bitrate(_, _, _), do: nil

  defp variable_bitrate?(%{kind: :info}, _), do: false
  defp variable_bitrate?(%{kind: kind}, _) when kind in [:xing, :vbri], do: true
  defp variable_bitrate?(_, stats), do: map_size(stats.bitrate_counts) > 1

  defp vbr(frame, first) do
    side =
      case {first.mpeg_version, first.channels} do
        {:"1", 1} -> 17
        {:"1", _} -> 32
        {_, 1} -> 9
        _ -> 17
      end

    offset = 4 + side + if(first.crc_present, do: 2, else: 0)
    # Some encoders place Xing at the conventional offset even if protection is set.
    xing_at(frame, offset) || xing_at(frame, 4 + side) || vbri_at(frame)
  end

  defp xing_at(frame, offset) when byte_size(frame) >= offset + 8 do
    case binary_part(frame, offset, byte_size(frame) - offset) do
      <<kind::binary-size(4), flags::32, rest::binary>> when kind in ["Xing", "Info"] ->
        {fields, remaining, complete} =
          xing_fields(
            rest,
            flags,
            [{1, :frame_count, 4}, {2, :byte_count, 4}, {4, :toc, 100}, {8, :quality, 4}],
            %{}
          )

        Map.merge(fields, %{
          kind: if(kind == "Xing", do: :xing, else: :info),
          offset_in_frame: offset,
          flags: flags,
          complete: complete,
          lame: if(complete, do: lame(remaining))
        })

      _ ->
        nil
    end
  end

  defp xing_at(_, _), do: nil

  defp xing_fields(rest, _, [], fields), do: {fields, rest, true}

  defp xing_fields(rest, flags, [{mask, key, size} | fields], acc) do
    cond do
      band(flags, mask) == 0 ->
        xing_fields(rest, flags, fields, acc)

      byte_size(rest) < size ->
        {acc, rest, false}

      true ->
        raw = binary_part(rest, 0, size)
        value = if key == :toc, do: :binary.bin_to_list(raw), else: :binary.decode_unsigned(raw)

        xing_fields(
          binary_part(rest, size, byte_size(rest) - size),
          flags,
          fields,
          Map.put(acc, key, value)
        )
    end
  end

  defp lame(
         <<encoder::binary-size(9), revision::4, method::4, lowpass, peak::32, track_gain::16,
           album_gain::16, flags, bitrate, delay::12, padding::12, misc, mp3gain::signed-8,
           preset::16, music_length::32, music_crc::16, tag_crc::16, _::binary>>
       ) do
    if String.starts_with?(encoder, ["LAME", "Lavf", "Lavc", "GOGO"]) do
      %{
        encoder: :binary.copy(encoder),
        revision: revision,
        vbr_method: method,
        lowpass_hz: lowpass * 100,
        peak_bits: peak,
        track_gain_raw: track_gain,
        album_gain_raw: album_gain,
        flags: flags,
        bitrate_kbps: bitrate,
        encoder_delay: delay,
        encoder_padding: padding,
        misc: misc,
        mp3gain: mp3gain,
        preset: preset,
        music_bytes: music_length,
        music_crc: music_crc,
        tag_crc: tag_crc
      }
    end
  end

  defp lame(_), do: nil

  defp vbri_at(frame) when byte_size(frame) >= 62 do
    case binary_part(frame, 36, byte_size(frame) - 36) do
      <<"VBRI", version::16, delay::16, quality::16, bytes::32, frames::32, count::16, scale::16,
        entry_size::16, frames_per_entry::16, rest::binary>> ->
        {entries, complete} = toc(rest, count, entry_size)

        %{
          kind: :vbri,
          offset_in_frame: 36,
          version: version,
          delay: delay,
          quality: quality,
          byte_count: bytes,
          frame_count: frames,
          entry_count: count,
          scale: scale,
          entry_size: entry_size,
          frames_per_entry: frames_per_entry,
          toc: entries,
          complete: complete
        }

      _ ->
        nil
    end
  end

  defp vbri_at(_), do: nil

  defp toc(rest, count, size) when size in 1..4 do
    actual = min(count, div(byte_size(rest), size))
    data = binary_part(rest, 0, actual * size)
    {for(<<entry::size(size * 8) <- data>>, do: entry), actual == count}
  end

  defp toc(_, _, _), do: {[], false}
end
