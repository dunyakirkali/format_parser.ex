defmodule FormatParser.Archive.RAR4 do
  @moduledoc "Legacy RAR 1.5–4.x header reader. Compressed payloads remain opaque."
  import Bitwise
  import FormatParser.Archive.RARFields
  alias FormatParser.Archive.{RAR4Name, ZIPFields}

  @doc "Reads one RAR4 block at its declared offset."
  @spec block(binary(), non_neg_integer()) :: {:ok, map()} | {:error, atom()}
  def block(file, offset) do
    with <<crc::little-16, id, flags::little-16, size::little-16>> <-
           ZIPFields.slice(file, offset, 7),
         true <- size >= 7,
         <<_::binary-size(7), body::binary>> = raw <- ZIPFields.slice(file, offset, size),
         {:ok, details, data_size, coverage} <- details(id, flags, body),
         true <- band(:erlang.crc32(binary_part(raw, 2, coverage + 5)), 0xFFFF) == crc do
      type =
        Map.get(
          %{
            0x73 => :main,
            0x74 => :file,
            0x75 => :comment,
            0x76 => :authenticity,
            0x77 => :old_service,
            0x78 => :recovery,
            0x79 => :signature,
            0x7A => :service,
            0x7B => :end
          },
          id,
          :unknown
        )

      {:ok,
       %{
         offset: offset,
         type: type,
         type_id: id,
         flags: flags,
         header_size: size,
         header_crc: crc,
         header_crc_valid: true,
         header_crc_covered_bytes: coverage + 5,
         data_size: data_size,
         skip_unknown: flag?(flags, 0x4000),
         split_before: type in [:file, :service] and flag?(flags, 1),
         split_after: type in [:file, :service] and flag?(flags, 2),
         details: details,
         extras: [],
         warnings: []
       }}
    else
      false -> {:error, :invalid_rar_header_crc_or_size}
      _ -> {:error, :truncated_or_invalid_rar_header}
    end
  end

  defp details(0x73, flags, <<reserved1::little-16, reserved2::little-32, rest::binary>> = body) do
    embedded_comment = flag?(flags, 2)

    result = %{
      flags: flags,
      volume: flag?(flags, 1),
      first_volume: flag?(flags, 0x100),
      solid: flag?(flags, 8),
      locked: flag?(flags, 4),
      headers_encrypted: flag?(flags, 0x80),
      recovery: flag?(flags, 0x40),
      authenticity: flag?(flags, 0x20),
      new_volume_numbering: flag?(flags, 0x10),
      reserved1: reserved1,
      reserved2: reserved2,
      embedded_comment: if(embedded_comment, do: comment(rest))
    }

    {:ok, result, 0, if(embedded_comment, do: 6, else: byte_size(body))}
  end

  defp details(id, flags, body) when id in [0x74, 0x7A], do: file_details(id, flags, body)
  defp details(0x75, _, body) when byte_size(body) >= 6, do: {:ok, comment_body(body), 0, 6}

  defp details(
         0x78,
         _,
         <<length::little-32, version, sectors::little-16, blocks::little-32, _::binary>> = body
       ),
       do:
         {:ok, %{version: version, recovery_sectors: sectors, protected_blocks: blocks}, length,
          byte_size(body)}

  defp details(0x7B, flags, body) do
    with {:ok, crc, rest} <- integer(body, flags, 2, 4),
         {:ok, volume, _} <- integer(rest, flags, 8, 2) do
      {:ok, %{next_volume: flag?(flags, 1), archive_crc32: crc, volume_number: volume}, 0,
       byte_size(body)}
    end
  end

  defp details(id, _, _) when id in [0x73, 0x75, 0x78], do: :error

  defp details(_, flags, <<length::little-32, _::binary>> = body) when band(flags, 0x8000) != 0,
    do: {:ok, %{}, length, byte_size(body)}

  defp details(_, flags, body) when band(flags, 0x8000) == 0, do: {:ok, %{}, 0, byte_size(body)}
  defp details(_, _, _), do: :error

  defp file_details(
         id,
         flags,
         <<pack::little-32, unpack::little-32, host, crc::little-32, time::little-32, version,
           method_id, name_size::little-16, attrs::little-32, rest::binary>> = body
       )
       when name_size <= 4096 do
    with {:ok, packed, unpacked, rest} <- sizes(rest, flags, pack, unpack),
         {:ok, raw_name, rest} <- take(rest, name_size),
         {:ok, timestamps, remaining} <- optional_fields(id, rest, flags, time) do
      meta = %{
        host_os_id: host,
        host_os: platform(host),
        crc32: crc,
        modified_at: dos_time(time),
        unpack_version: version,
        attributes: attributes(attrs, platform(host), band(flags, 0xE0) == 0xE0),
        compression: compression(flags, method_id, id),
        uncompressed_size: unpacked,
        encrypted: flag?(flags, 4),
        salt_present: flag?(flags, 0x400),
        old_file_version: flag?(flags, 0x800),
        timestamps: timestamps
      }

      {name, encoding} = RAR4Name.decode(raw_name, flag?(flags, 0x200))
      old_comment = id == 0x74 and flag?(flags, 8)

      result =
        Map.merge(meta, %{
          name: name,
          name_encoding: encoding,
          path_issues: path_issues(name),
          embedded_comment: if(old_comment, do: comment(remaining)),
          unrecognized_field_bytes: byte_size(remaining)
        })

      {:ok, result, packed,
       if(old_comment, do: byte_size(body) - byte_size(remaining), else: byte_size(body))}
    end
  end

  defp file_details(_, _, _), do: :error

  defp sizes(<<p::little-32, u::little-32, rest::binary>>, flags, pack, unpack)
       when band(flags, 0x100) != 0,
       do: {:ok, bsl(p, 32) + pack, bsl(u, 32) + unpack, rest}

  defp sizes(rest, flags, pack, unpack) when band(flags, 0x100) == 0,
    do: {:ok, pack, if(unpack != 0xFFFFFFFF, do: unpack), rest}

  defp sizes(_, _, _, _), do: :error

  defp platform(host),
    do:
      Map.get(
        %{0 => :ms_dos, 1 => :os2, 2 => :windows, 3 => :unix, 4 => :macintosh, 5 => :beos},
        host,
        :unknown
      )

  defp compression(flags, method_id, id) do
    dictionary = band(bsr(flags, 5), 7)

    %{
      method_id: method_id,
      method: if(method_id in 0x30..0x35, do: method(method_id - 0x30), else: :unknown),
      dictionary_size: if(dictionary < 7, do: bsl(65_536, dictionary)),
      solid: id == 0x74 and flag?(flags, 0x10),
      dependent: id == 0x7A and flag?(flags, 0x10)
    }
  end

  defp optional_fields(0x7A, rest, _, _), do: {:ok, %{}, rest}

  defp optional_fields(_, bytes, flags, time) do
    with {:ok, _, rest} <- take(bytes, if(flag?(flags, 0x400), do: 8, else: 0)) do
      extended(rest, flags, time)
    end
  end

  defp extended(rest, flags, _) when band(flags, 0x1000) == 0, do: {:ok, %{}, rest}

  defp extended(<<flags::little-16, rest::binary>>, _, time) do
    extended_times(
      rest,
      flags,
      [{:modified, 12}, {:created, 8}, {:accessed, 4}, {:archived, 0}],
      time,
      %{}
    )
  end

  defp extended(_, _, _), do: :error
  defp extended_times(rest, _, [], _, acc), do: {:ok, acc, rest}

  defp extended_times(bytes, flags, [{key, shift} | tail], time, acc) do
    nibble = band(bsr(flags, shift), 15)

    with {:ok, value, rest} <- extended_time(bytes, nibble, key, time) do
      extended_times(rest, flags, tail, time, if(value, do: Map.put(acc, key, value), else: acc))
    end
  end

  defp extended_time(bytes, nibble, _, _) when band(nibble, 8) == 0, do: {:ok, nil, bytes}

  defp extended_time(bytes, nibble, key, time) do
    with {:ok, stamp, rest} <-
           if(key == :modified, do: {:ok, time, bytes}, else: integer(bytes, 1, 1, 4)),
         {:ok, frac, rest} <- take(rest, band(nibble, 3)) do
      ns = bsl(:binary.decode_unsigned(frac, :little), (3 - byte_size(frac)) * 8) * 100
      {:ok, %{local_time: dos_time(stamp), add_second: flag?(nibble, 4), nanoseconds: ns}, rest}
    end
  end

  defp integer(bytes, flags, mask, size) do
    if flag?(flags, mask) do
      with {:ok, value, rest} <- take(bytes, size),
           do: {:ok, :binary.decode_unsigned(value, :little), rest}
    else
      {:ok, nil, bytes}
    end
  end

  defp comment(<<crc::little-16, 0x75, flags::little-16, size::little-16, rest::binary>>)
       when size >= 13 and size - 7 <= byte_size(rest) do
    body = binary_part(rest, 0, size - 7)
    head = <<0x75, flags::little-16, size::little-16, binary_part(body, 0, 6)::binary>>
    if band(:erlang.crc32(head), 0xFFFF) == crc, do: comment_body(body), else: %{invalid: true}
  end

  defp comment(_), do: %{invalid: true}

  defp comment_body(<<size::little-16, version, method_id, crc::little-16, data::binary>>) do
    stored =
      method_id == 0x30 and size == byte_size(data) and band(:erlang.crc32(data), 0xFFFF) == crc

    %{
      uncompressed_size: size,
      unpack_version: version,
      method_id: method_id,
      crc16: crc,
      text: if(stored, do: text(data)),
      opaque: !stored
    }
  end
end
