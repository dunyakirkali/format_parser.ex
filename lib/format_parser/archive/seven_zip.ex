defmodule FormatParser.Archive.SevenZip do
  @moduledoc """
  Checks 7z start and next header CRCs and inventories file and folder metadata.
  Only supported bounded metadata-header streams may be decoded; never file data.
  """
  alias FormatParser.Archive

  alias FormatParser.Archive.{
    SevenZipFields,
    SevenZipFiles,
    SevenZipLZMA,
    SevenZipStreams,
    ZIPFields
  }

  @header_limit 2_097_152
  @decoded_limit 524_288

  @doc "Reads metadata from a supplied 7z archive binary."
  @spec parse(binary()) :: Archive.t()
  def parse(bytes) do
    result =
      case bytes do
        <<"7z", 0xBC, 0xAF, 0x27, 0x1C, major, minor, crc::little-32, start::binary-size(20),
          _::binary>> ->
          signature(bytes, major, minor, crc, start)

        _ ->
          %{warnings: [:truncated_7z_signature_header]}
      end

    %Archive{
      format: :"7z",
      intrinsics:
        Map.merge(
          %{complete: false, entries: [], file_payloads_read: false, warnings: []},
          result
        )
    }
  end

  defp signature(
         file,
         major,
         minor,
         crc,
         <<offset::little-64, size::little-64, next_crc::little-32>> = start
       ) do
    absolute = 32 + offset
    valid = :erlang.crc32(start) == crc

    base = %{
      version: %{major: major, minor: minor},
      start_header_crc32: crc,
      start_header_crc_valid: valid,
      next_header_offset: absolute,
      next_header_size: size,
      next_header_crc32: next_crc,
      trailing_bytes: max(0, byte_size(file) - absolute - size)
    }

    Map.merge(base, read_next(file, base))
  end

  defp read_next(_, %{start_header_crc_valid: false}), do: %{warnings: [:invalid_7z_start_crc]}

  defp read_next(_, %{version: %{major: major}}) when major != 0,
    do: %{warnings: [:unsupported_7z_version]}

  defp read_next(_, %{next_header_size: size}) when size > @header_limit,
    do: %{warnings: [:seven_zip_header_size_limit]}

  defp read_next(file, base) do
    case ZIPFields.slice(file, base.next_header_offset, base.next_header_size) do
      nil -> %{warnings: [:truncated_7z_next_header]}
      data -> verified_next(file, base, data)
    end
  end

  defp verified_next(file, base, data) do
    if :erlang.crc32(data) == base.next_header_crc32 do
      Map.put(next(file, base.next_header_offset, data), :next_header_crc_valid, true)
    else
      %{warnings: [:invalid_7z_next_crc], next_header_crc_valid: false}
    end
  end

  defp next(_, _, <<>>),
    do: %{header_encoding: :none, complete: true, statistics: statistics([], nil)}

  defp next(file, limit, <<1, body::binary>>), do: plain(file, limit, body, :plain)

  defp next(file, limit, <<0x17, body::binary>>) do
    case SevenZipStreams.parse(body) do
      {:ok, streams, <<>>} -> encoded(file, limit, streams)
      _ -> %{header_encoding: :encoded, warnings: [:invalid_7z_encoded_streams]}
    end
  end

  defp next(_, _, _), do: %{warnings: [:unknown_7z_next_header]}

  defp plain(file, limit, body, encoding) do
    with {:ok, info, <<>>} <- header(body, %{}, 0),
         streams = bounds(Map.get(info, :main_streams), file, limit),
         additional = bounds(Map.get(info, :additional_streams), file, limit),
         {:ok, entries} <- SevenZipFiles.entries(Map.get(info, :files), streams) do
      files = Map.get(info, :files, %{properties: [], count: 0})
      warnings = header_warnings(streams, additional, files)

      %{
        header_encoding: encoding,
        complete: warnings == [],
        entries: entries,
        file_properties: files.properties,
        file_count: files.count,
        main_streams: streams,
        additional_streams: additional,
        archive_properties: Map.get(info, :archive_properties, []),
        statistics: statistics(entries, streams),
        warnings: warnings
      }
    else
      _ -> %{header_encoding: encoding, warnings: [:invalid_or_unsupported_7z_plain_header]}
    end
  end

  defp header(<<0, rest::binary>>, acc, _), do: {:ok, acc, rest}

  defp header(<<id, rest::binary>>, acc, previous) when id > previous and id in 2..5 do
    with {:ok, key, value, tail} <- section(id, rest),
         do: header(tail, Map.put(acc, key, value), id)
  end

  defp header(_, _, _), do: :error

  defp section(2, bytes) do
    with {:ok, props, tail} <- SevenZipFields.properties(bytes) do
      {:ok, :archive_properties,
       Enum.map(Enum.sort(props), fn {id, value} -> %{id: id, size: byte_size(value)} end), tail}
    end
  end

  defp section(3, bytes), do: streams(:additional_streams, bytes)
  defp section(4, bytes), do: streams(:main_streams, bytes)

  defp section(5, bytes) do
    with {:ok, value, tail} <- SevenZipFiles.parse(bytes), do: {:ok, :files, value, tail}
  end

  defp streams(key, bytes) do
    with {:ok, value, rest} <- SevenZipStreams.parse(bytes), do: {:ok, key, value, rest}
  end

  defp encoded(file, limit, streams) do
    streams = bounds(streams, file, limit)

    base = %{
      header_encoding: :encoded,
      encoded_header_streams: streams,
      headers_encrypted: streams.encrypted
    }

    Map.merge(base, decode_header(file, limit, streams))
  end

  defp decode_header(_, _, %{encrypted: true}), do: %{warnings: [:encrypted_7z_headers]}

  defp decode_header(file, limit, %{
         folders: [
           %{
             coders: [%{input_streams: 1, output_streams: 1} = coder],
             bindings: [],
             substreams: [_],
             uncompressed_size: size,
             crc32: crc
           }
         ],
         packed_streams: [%{in_bounds: true, size: packed} = stream]
       })
       when size <= @decoded_limit and packed <= @header_limit do
    with data when is_binary(data) <- ZIPFields.slice(file, stream.offset, packed),
         true <- crc_valid?(data, stream.crc32),
         {:ok, decoded} <- decode(coder, data, size),
         true <- crc_valid?(decoded, crc),
         <<1, body::binary>> <- decoded do
      Map.merge(plain(file, min(limit, stream.offset), body, :encoded), %{
        metadata_header_decoded: true,
        decoded_header_crc_valid: if(crc, do: true)
      })
    else
      _ -> %{warnings: [:invalid_or_unsupported_7z_encoded_header]}
    end
  end

  defp decode_header(_, _, _), do: %{warnings: [:unsupported_7z_encoded_header_graph_or_limit]}

  defp decode(%{method: :copy}, data, size) when byte_size(data) == size, do: {:ok, data}

  defp decode(%{method: method, properties: props}, bytes, size)
       when method in [:lzma, :lzma2] and is_binary(props),
       do: SevenZipLZMA.decode(method, props, bytes, size)

  defp decode(_, _, _), do: :error
  defp crc_valid?(_, nil), do: true
  defp crc_valid?(data, crc), do: :erlang.crc32(data) == crc

  defp bounds(nil, _, _), do: nil

  defp bounds(streams, file, limit) do
    limit = min(limit, byte_size(file))
    packed = Enum.map(streams.packed_streams, &extent(&1, limit))

    folders =
      Enum.map(streams.folders, fn folder ->
        Map.update!(
          folder,
          :packed_streams,
          &Enum.map(&1, fn stream -> extent(stream, limit) end)
        )
      end)

    %{streams | packed_streams: packed, folders: folders}
  end

  defp extent(stream, limit),
    do: Map.put(stream, :in_bounds, stream.offset >= 32 and stream.offset + stream.size <= limit)

  defp header_warnings(main, additional, files) do
    streams = Enum.reject([main, additional], &is_nil/1)
    extents = Enum.flat_map(streams, & &1.packed_streams)
    issues = if Enum.any?(extents, &(!&1.in_bounds)), do: [:invalid_7z_packed_extent], else: []
    issues = if overlapping?(extents), do: [:overlapping_7z_packed_streams | issues], else: issues

    issues ++
      if(Enum.any?(files.properties, & &1.external), do: [:external_7z_file_properties], else: [])
  end

  defp overlapping?(extents) do
    extents
    |> Enum.reject(&(&1.size == 0))
    |> Enum.sort_by(& &1.offset)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn [left, right] -> left.offset + left.size > right.offset end)
  end

  defp statistics(entries, streams) do
    %{
      entry_count: length(entries),
      files: Enum.count(entries, &(&1.kind == :file)),
      directories: Enum.count(entries, &(&1.kind == :directory)),
      links: Enum.count(entries, &(&1.kind == :symlink)),
      anti_entries: Enum.count(entries, &(&1.kind == :anti)),
      encrypted: Enum.count(entries, & &1.encrypted),
      uncompressed_bytes: Enum.sum(Enum.map(entries, & &1.size)),
      compressed_bytes:
        if(streams, do: Enum.sum(Enum.map(streams.packed_streams, & &1.size)), else: 0),
      solid: if(streams, do: streams.solid, else: false),
      compression_ratio:
        if(streams,
          do:
            ZIPFields.ratio(
              Enum.sum(Enum.map(streams.packed_streams, & &1.size)),
              Enum.sum(Enum.map(entries, & &1.size))
            )
        )
    }
  end
end
