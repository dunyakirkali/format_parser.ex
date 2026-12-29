defmodule FormatParser.Archive.GzipHeader do
  @moduledoc "Bounded RFC 1952 header, optional text, flags and extra-field descriptors."
  import Bitwise
  alias FormatParser.Archive.ZIPFields
  @max_text 4096
  @max_extras 128

  @doc "Reads a member header without interpreting the compressed data."
  @spec parse(binary(), non_neg_integer()) :: {:ok, map()} | {:error, atom(), map()}
  def parse(bytes, offset) do
    case bytes do
      <<0x1F, 0x8B, method, flags, mtime::little-32, xfl, os, rest::binary>> ->
        base = %{
          offset: offset,
          method_id: method,
          method: if(method == 8, do: :deflate, else: :unknown),
          flags: flags,
          text: flag?(flags, 1),
          header_crc_present: flag?(flags, 2),
          extra_present: flag?(flags, 4),
          filename_present: flag?(flags, 8),
          comment_present: flag?(flags, 16),
          reserved_flags: band(flags, 0xE0),
          mtime_raw: mtime,
          modified_at: if(mtime != 0, do: ZIPFields.unix_time(mtime)),
          extra_flags: xfl,
          compression_hint: hint(method, xfl),
          os_id: os,
          os: os_name(os)
        }

        optional(bytes, rest, base)

      _ ->
        {:error, :truncated_or_invalid_gzip_header, %{offset: offset}}
    end
  end

  defp optional(_, _, %{reserved_flags: flags} = base) when flags != 0,
    do: {:error, :reserved_gzip_header_flags, base}

  defp optional(_, _, %{method_id: method} = base) when method != 8,
    do: {:error, :unsupported_gzip_method, base}

  defp optional(bytes, rest, base) do
    with {:ok, extras, extra_size, rest} <- extra(rest, base.flags),
         {:ok, name, rest} <- text(rest, base.flags, 8),
         {:ok, comment, rest} <- text(rest, base.flags, 16),
         {:ok, crc, valid, tail} <- header_crc(bytes, rest, base.flags) do
      length = byte_size(bytes) - byte_size(tail)

      result =
        Map.merge(base, %{
          header_size: length,
          data_offset: base.offset + length,
          filename: name,
          filename_path_issues: if(name, do: ZIPFields.path_issues(name), else: []),
          comment: comment,
          extra_length: extra_size,
          extras: extras,
          header_crc16: crc,
          header_crc_valid: valid
        })

      if valid == false, do: {:error, :invalid_gzip_header_crc, result}, else: {:ok, result}
    else
      {:error, reason} -> {:error, reason, base}
    end
  end

  defp extra(bytes, flags) when band(flags, 4) == 0, do: {:ok, [], nil, bytes}

  defp extra(<<length::little-16, rest::binary>>, _) when byte_size(rest) >= length do
    <<fields::binary-size(length), tail::binary>> = rest
    with {:ok, extras} <- extras(fields, @max_extras, []), do: {:ok, extras, length, tail}
  end

  defp extra(_, _), do: {:error, :truncated_gzip_extra}
  defp extras(<<>>, _, acc), do: {:ok, Enum.reverse(acc)}
  defp extras(_, 0, _), do: {:error, :gzip_extra_limit}

  defp extras(<<id::binary-size(2), length::little-16, rest::binary>>, left, acc)
       when length <= byte_size(rest) do
    <<data::binary-size(length), tail::binary>> = rest

    descriptor = %{
      id: latin1(id),
      id_hex: Base.encode16(id, case: :lower),
      length: length,
      details: extra_details(id, data)
    }

    extras(tail, left - 1, [descriptor | acc])
  end

  defp extras(_, _, _), do: {:error, :invalid_gzip_extra}

  defp extra_details("BC", <<size::little-16>>),
    do: %{kind: :bgzf, declared_member_size: size + 1}

  defp extra_details("BC", _), do: %{kind: :invalid_bgzf}
  defp extra_details(_, _), do: %{kind: :unknown}

  defp text(bytes, flags, mask) when band(flags, mask) == 0, do: {:ok, nil, bytes}

  defp text(bytes, _, _) do
    case :binary.match(bytes, <<0>>, scope: {0, min(byte_size(bytes), @max_text + 1)}) do
      {length, 1} ->
        {:ok, latin1(binary_part(bytes, 0, length)),
         binary_part(bytes, length + 1, byte_size(bytes) - length - 1)}

      :nomatch when byte_size(bytes) > @max_text ->
        {:error, :gzip_header_text_limit}

      :nomatch ->
        {:error, :truncated_gzip_header_text}
    end
  end

  defp latin1(bytes), do: :binary.copy(:unicode.characters_to_binary(bytes, :latin1, :utf8))

  defp header_crc(_, bytes, flags) when band(flags, 2) == 0, do: {:ok, nil, nil, bytes}

  defp header_crc(all, <<crc::little-16, tail::binary>> = bytes, _) do
    size = byte_size(all) - byte_size(bytes)
    actual = band(:erlang.crc32(binary_part(all, 0, size)), 0xFFFF)
    {:ok, crc, actual == crc, tail}
  end

  defp header_crc(_, _, _), do: {:error, :truncated_gzip_header_crc}

  defp flag?(flags, mask), do: band(flags, mask) != 0
  defp hint(8, 2), do: :maximum_compression
  defp hint(8, 4), do: :fastest_compression
  defp hint(_, _), do: :unspecified

  defp os_name(id) do
    Map.get(
      %{
        0 => :fat,
        1 => :amiga,
        2 => :vms,
        3 => :unix,
        4 => :vm_cms,
        5 => :atari_tos,
        6 => :hpfs,
        7 => :macintosh,
        8 => :z_system,
        9 => :cp_m,
        10 => :tops20,
        11 => :ntfs,
        12 => :qdos,
        13 => :acorn_riscos
      },
      id,
      :unknown
    )
  end
end
