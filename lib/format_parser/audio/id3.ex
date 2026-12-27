defmodule FormatParser.Audio.ID3 do
  @moduledoc """
  Reads ID3v2.2, v2.3 and v2.4 headers, extended headers, frames and optional footers.
  """
  import Bitwise
  alias FormatParser.Audio.{ID3Frames, ID3Text}

  @max_tag 16 * 1024 * 1024
  @max_tags 8

  @doc "Reads successive leading tags without scanning their payload for MPEG sync."
  @spec leading(binary()) :: {list(), non_neg_integer()}
  def leading(file), do: leading(file, 0, @max_tags, [])

  defp leading(file, offset, left, acc) when offset < byte_size(file) and left > 0 do
    case parse(binary_part(file, offset, byte_size(file) - offset), offset) do
      {tag, next} -> leading(file, next, left - 1, [tag | acc])
      nil -> {Enum.reverse(acc), offset}
    end
  end

  defp leading(_, offset, _, acc), do: {Enum.reverse(acc), offset}

  @doc "Reads a trailing v2.4 tag located by its footer."
  @spec trailing(binary(), non_neg_integer()) :: {map() | nil, non_neg_integer()}
  def trailing(file, stop) when stop >= 20 do
    case binary_part(file, stop - 10, 10) do
      <<"3DI", 4, _revision, flags, size::binary-size(4)>> ->
        locate_footer(file, stop, bit?(flags, 0x10), ID3Text.synchsafe(size))

      _ ->
        {nil, stop}
    end
  end

  def trailing(_, stop), do: {nil, stop}

  defp locate_footer(file, stop, true, length) when is_integer(length) and length + 20 <= stop do
    offset = stop - length - 20

    case parse(binary_part(file, offset, stop - offset), offset) do
      {%{footer_valid: true} = tag, ^stop} -> {tag, offset}
      _ -> {nil, stop}
    end
  end

  defp locate_footer(_, stop, _, _), do: {nil, stop}

  defp parse(
         <<"ID3", version, revision, flags, size_bytes::binary-size(4), rest::binary>>,
         offset
       )
       when version in [2, 3, 4] and revision != 255 do
    size = ID3Text.synchsafe(size_bytes)
    if is_integer(size), do: tag(version, revision, flags, size, size_bytes, rest, offset)
  end

  defp parse(_, _), do: nil

  defp tag(version, revision, flags, size, size_bytes, rest, offset) do
    footer = version == 4 and bit?(flags, 0x10)
    available = min(size, byte_size(rest))
    body = binary_part(rest, 0, available)
    footer_size = if footer, do: 10, else: 0
    complete = size + footer_size <= byte_size(rest)

    footer_valid =
      footer_valid?(
        rest,
        size,
        footer,
        complete,
        <<"3DI", version, revision, flags, size_bytes::binary>>
      )

    unsync = bit?(flags, 0x80)
    extended = extended?(version, flags)
    {ext, frames, warnings, padding} = decode_body(body, version, flags, extended, unsync, size)

    warnings =
      warnings
      |> flag(available != size, :truncated_id3_tag)
      |> flag(footer and not footer_valid, :invalid_id3_footer)

    info = %{
      version: version,
      revision: revision,
      flags: flags,
      offset: offset,
      declared_size: size,
      available_size: available,
      complete: complete,
      unsynchronised: unsync,
      extended_header: ext,
      experimental: extended_flag?(version, flags, 0x20),
      footer: footer,
      footer_valid: footer_valid,
      padding_bytes: padding,
      offset_space: offset_space(version, unsync),
      frames: frames,
      tags: tags(frames),
      warnings: warnings
    }

    {info, offset + 10 + min(size + footer_size, byte_size(rest))}
  end

  defp extended?(version, flags), do: extended_flag?(version, flags, 0x40)
  defp extended_flag?(version, flags, mask), do: version in [3, 4] and bit?(flags, mask)
  defp offset_space(version, true) when version < 4, do: :deunsynchronised_tag_body
  defp offset_space(_, _), do: :tag_body

  defp footer_valid?(rest, size, true, true, expected),
    do: binary_part(rest, size, 10) == expected

  defp footer_valid?(_, _, _, _, _), do: false

  defp decode_body(_, _, _, _, _, size) when size > @max_tag,
    do: {nil, [], [:id3_tag_size_limit], 0}

  defp decode_body(_, 2, flags, _, _, _) when band(flags, 0x40) != 0,
    do: {nil, [], [:unsupported_v22_compression], 0}

  defp decode_body(body, version, _, extended, unsync, _) do
    body = if unsync and version < 4, do: ID3Text.unsync(body), else: body

    case extended_header(body, version, extended) do
      {:ok, ext, rest, offset} ->
        {frames, issues, padding} =
          ID3Frames.parse(rest, version, offset, unsync and version == 4)

        {ext, frames, issues, padding}

      :error ->
        {nil, [], [:invalid_id3_extended_header], 0}
    end
  end

  defp extended_header(body, _, false), do: {:ok, nil, body, 0}

  defp extended_header(<<size::32, rest::binary>>, 3, true)
       when size >= 6 and size <= byte_size(rest) do
    ext = binary_part(rest, 0, size)
    <<flags::16, padding::32, additional::binary>> = ext

    crc =
      if bit?(flags, 0x8000) and byte_size(additional) >= 4,
        do: :binary.decode_unsigned(binary_part(additional, 0, 4))

    info = %{
      size: size + 4,
      flags: flags,
      padding: padding,
      crc: crc,
      additional: prefix(additional)
    }

    {:ok, info, binary_part(rest, size, byte_size(rest) - size), size + 4}
  end

  defp extended_header(<<size_bytes::binary-size(4), rest::binary>>, 4, true) do
    size = ID3Text.synchsafe(size_bytes)

    if is_integer(size) and size >= 6 and size - 4 <= byte_size(rest) do
      ext = binary_part(rest, 0, size - 4)
      <<flag_count, flags, additional::binary>> = ext

      info = %{
        size: size,
        flag_count: flag_count,
        flags: flags,
        update: bit?(flags, 0x40),
        additional: prefix(additional)
      }

      info = Map.merge(info, v24_extra(additional, flags))
      {:ok, info, binary_part(rest, size - 4, byte_size(rest) - size + 4), size}
    else
      :error
    end
  end

  defp extended_header(_, _, _), do: :error

  defp v24_extra(data, flags) do
    Enum.reduce(
      [{0x40, :update_data}, {0x20, :crc_data}, {0x10, :restrictions_data}],
      {%{}, data},
      fn {mask, key}, state -> v24_field(bit?(flags, mask), key, state) end
    )
    |> elem(0)
  end

  defp v24_field(false, _, state), do: state

  defp v24_field(true, key, {acc, <<n, tail::binary>>}) when byte_size(tail) >= n do
    {Map.put(acc, key, prefix(binary_part(tail, 0, n))),
     binary_part(tail, n, byte_size(tail) - n)}
  end

  defp v24_field(true, _, {acc, _}), do: {Map.put(acc, :incomplete, true), <<>>}

  defp tags(frames) do
    frames
    |> Enum.flat_map(fn
      %{canonical_id: id, value: %{text: text}} when is_list(text) ->
        Enum.map(text, &{id, &1})

      _ ->
        []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp prefix(data), do: :binary.copy(binary_part(data, 0, min(byte_size(data), 65_536)))
  defp flag(warnings, true, issue), do: [issue | warnings]
  defp flag(warnings, false, _), do: warnings
  defp bit?(flags, mask), do: band(flags, mask) != 0
end
