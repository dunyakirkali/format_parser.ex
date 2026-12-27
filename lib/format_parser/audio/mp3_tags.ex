defmodule FormatParser.Audio.MP3Tags do
  @moduledoc """
  Reads trailing ID3v1/v1.1, enhanced TAG+ and APEv1/v2 metadata.
  """
  import Bitwise
  alias FormatParser.Audio.ID3Text

  @raw_limit 65_536
  @max_ape_size 16 * 1024 * 1024
  @max_items 4096

  @doc "Returns metadata and the end of the audio region, excluding recognized trailing tags."
  @spec trailing(binary()) :: {map(), non_neg_integer()}
  def trailing(file) do
    {id3v1, stop} = id3v1(file, byte_size(file))
    {enhanced, stop} = if id3v1, do: enhanced(file, stop), else: {nil, stop}
    {ape, stop} = ape(file, stop)
    {%{id3v1: id3v1, enhanced_id3v1: enhanced, ape: ape}, stop}
  end

  defp id3v1(file, stop) when stop >= 128 do
    case binary_part(file, stop - 128, 128) do
      <<"TAG", title::binary-size(30), artist::binary-size(30), album::binary-size(30),
        year::binary-size(4), comment::binary-size(30), genre>> ->
        {comment, track} =
          case comment do
            <<text::binary-size(28), 0, track>> when track > 0 -> {text, track}
            _ -> {comment, nil}
          end

        {%{
           version: if(track, do: "1.1", else: "1.0"),
           title: latin(title),
           artist: latin(artist),
           album: latin(album),
           year: latin(year),
           comment: latin(comment),
           track: track,
           genre_id: genre,
           offset: stop - 128
         }, stop - 128}

      _ ->
        {nil, stop}
    end
  end

  defp id3v1(_, stop), do: {nil, stop}

  defp enhanced(file, stop) when stop >= 227 do
    case binary_part(file, stop - 227, 227) do
      <<"TAG+", title::binary-size(60), artist::binary-size(60), album::binary-size(60), speed,
        genre::binary-size(30), start::binary-size(6), finish::binary-size(6)>> ->
        {%{
           title: latin(title),
           artist: latin(artist),
           album: latin(album),
           speed: speed,
           genre: latin(genre),
           start_time: latin(start),
           end_time: latin(finish),
           offset: stop - 227
         }, stop - 227}

      _ ->
        {nil, stop}
    end
  end

  defp enhanced(_, stop), do: {nil, stop}

  defp ape(file, stop) when stop >= 32 do
    case binary_part(file, stop - 32, 32) do
      <<"APETAGEX", version::little-32, size::little-32, count::little-32, flags::little-32,
        _::64>>
      when version in [1000, 2000] and size >= 32 and size <= stop and size <= @max_ape_size ->
        start = stop - size
        data = binary_part(file, start, size - 32)
        {items, complete} = items(data, count, @max_items, [])

        header =
          band(flags, 0x80000000) != 0 and start >= 32 and
            matching_header?(file, start - 32, version, size, count)

        tag_start = if header, do: start - 32, else: start

        {%{
           version: version,
           size: size,
           item_count: count,
           flags: flags,
           offset: tag_start,
           header_present: header,
           items: items,
           complete: complete
         }, tag_start}

      _ ->
        {nil, stop}
    end
  end

  defp ape(_, stop), do: {nil, stop}

  defp matching_header?(file, offset, version, size, count) do
    case binary_part(file, offset, 32) do
      <<"APETAGEX", ^version::little-32, ^size::little-32, ^count::little-32, flags::little-32,
        _::64>> ->
        band(flags, 0x20000000) != 0

      _ ->
        false
    end
  end

  defp items(rest, 0, _, acc), do: {Enum.reverse(acc), rest == <<>>}
  defp items(_, _, 0, acc), do: {Enum.reverse(acc), false}

  defp items(<<size::little-32, flags::little-32, rest::binary>>, n, left, acc) do
    case :binary.split(rest, <<0>>) do
      [key, payload] when byte_size(key) in 2..255 and size <= byte_size(payload) ->
        value = binary_part(payload, 0, size)
        type = band(flags >>> 1, 3)

        entry = %{
          key: :binary.copy(key),
          flags: flags,
          type: type,
          read_only: band(flags, 1) != 0,
          size: size,
          value: ape_value(type, key, value)
        }

        items(binary_part(payload, size, byte_size(payload) - size), n - 1, left - 1, [
          entry | acc
        ])

      _ ->
        {Enum.reverse(acc), false}
    end
  end

  defp items(_, _, _, acc), do: {Enum.reverse(acc), false}

  defp ape_value(type, _, data) when type in [0, 2] do
    case ID3Text.values(data, 3) do
      values when is_list(values) -> %{text: values}
      _ -> raw(data)
    end
  end

  defp ape_value(1, <<"Cover Art", _::binary>>, data) do
    case :binary.split(data, <<0>>) do
      [filename, body] -> %{filename: :binary.copy(filename), data_size: byte_size(body)}
      _ -> raw(data)
    end
  end

  defp ape_value(_, _, data), do: raw(data)

  defp raw(data) do
    n = min(byte_size(data), @raw_limit)

    %{
      data: :binary.copy(binary_part(data, 0, n)),
      data_size: byte_size(data),
      data_complete: n == byte_size(data)
    }
  end

  defp latin(data) do
    data |> :binary.split(<<0>>) |> hd() |> ID3Text.text(0) |> String.trim_trailing()
  end
end
