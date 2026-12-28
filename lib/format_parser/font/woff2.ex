defmodule FormatParser.Font.WOFF2 do
  @moduledoc """
  WOFF2 container metadata and table/collection descriptors. The Brotli
  streams remain opaque: this parser validates declared container ranges
  and directory encodings, not compressed content or reconstructed SFNT.
  """
  import Bitwise
  alias FormatParser.Font
  alias FormatParser.Font.{SFNT, WOFF2Collection, WOFF2Directory}

  @doc "Reads WOFF2 container and directory metadata without decoding Brotli payloads."
  @spec parse(binary()) :: Font.t()
  def parse(file) do
    case header(file) do
      {:ok, header, tail} ->
        body(file, header, tail)

      :error ->
        result(
          %{
            header: nil,
            tables: [],
            collection: nil,
            compressed_data: nil,
            metadata: nil,
            private_data: nil
          },
          [:truncated_woff2_header]
        )
    end
  end

  defp header(
         <<"wOF2", flavor::binary-4, length::32, count::16, reserved::16, sfnt::32,
           compressed::32, major::16, minor::16, meta_offset::32, meta_length::32,
           meta_original::32, priv_offset::32, priv_length::32, tail::binary>>
       ) do
    {:ok,
     %{
       flavor: SFNT.tag(flavor),
       flavor_value: :binary.decode_unsigned(flavor),
       sfnt_format: WOFF2Collection.flavor(flavor),
       length: length,
       table_count: count,
       reserved: reserved,
       total_sfnt_size: sfnt,
       total_compressed_size: compressed,
       version: {major, minor},
       metadata_offset: meta_offset,
       metadata_length: meta_length,
       metadata_original_length: meta_original,
       private_offset: priv_offset,
       private_length: priv_length
     }, tail}
  end

  defp header(_), do: :error

  defp body(file, header, tail) do
    {tables, rest, directory_warnings} = WOFF2Directory.parse(tail, header.table_count)
    {collection, rest, collection_warnings} = collection(rest, header.sfnt_format, tables)
    totals = totals(tables, collection, header, is_binary(rest))
    {stream, metadata, private, padding, ranges_warnings} = blocks(file, header, rest, totals)

    wrapper = %{
      header: header,
      tables: tables,
      collection: collection,
      totals: totals,
      compressed_data: stream,
      metadata: metadata,
      private_data: private,
      terminal_padding_bytes: padding,
      payload_decoded: false,
      sfnt_metadata_available: false
    }

    warnings =
      header_warnings(file, header) ++
        directory_warnings ++ collection_warnings ++ ranges_warnings

    result(wrapper, warnings)
  end

  defp result(wrapper, warnings) do
    %Font{
      format: :woff2,
      intrinsics: %{
        woff2:
          Map.merge(
            %{
              payload_decoded: false,
              sfnt_metadata_available: false,
              totals: nil,
              terminal_padding_bytes: nil
            },
            wrapper
          ),
        complete: false,
        container_complete: warnings == [],
        warnings: Enum.uniq(warnings ++ [:woff2_brotli_payload_not_decoded])
      }
    }
  end

  defp header_warnings(file, h) do
    checks = [
      {h.length != byte_size(file), :woff2_length_mismatch},
      {h.reserved != 0, :invalid_woff2_reserved},
      {h.total_compressed_size == 0, :invalid_woff2_compressed_size},
      {h.sfnt_format == nil, :unsupported_woff2_flavor}
    ]

    for {true, warning} <- checks, do: warning
  end

  defp collection(nil, _, _), do: {nil, nil, []}

  defp collection(rest, :collection, tables),
    do: WOFF2Collection.parse(rest, tables)

  defp collection(rest, format, tables),
    do: {nil, rest, WOFF2Directory.font_warnings(tables, false, format)}

  defp blocks(_, h, nil, _) do
    {nil, metadata_descriptor(h, false), private_descriptor(h, false), nil,
     [:woff2_block_offsets_unknown]}
  end

  defp blocks(file, h, rest, totals) do
    offset = byte_size(file) - byte_size(rest)
    finish = offset + h.total_compressed_size
    stream = stream_descriptor(file, offset, h.total_compressed_size, totals.stream_table_bytes)
    {metadata, meta_finish, meta_warnings} = metadata(file, h, finish)
    {private, final, private_warnings} = private(file, h, meta_finish)

    warnings = if stream.valid, do: [], else: [:invalid_woff2_compressed_block]
    warnings = warnings ++ meta_warnings ++ private_warnings

    padding = terminal_padding(file, final, h.private_offset)

    warnings =
      if is_integer(padding), do: warnings, else: [:woff2_trailing_or_missing_data | warnings]

    {stream, metadata, private, padding, warnings}
  end

  # Reference encoders may align a final compressed/metadata block even
  # without a following optional block. A private block must end exactly.
  defp terminal_padding(file, final, _) when final == byte_size(file), do: 0

  defp terminal_padding(file, final, 0) when final < byte_size(file) do
    count = byte_size(file) - final

    if count in 1..3 and rem(byte_size(file), 4) == 0 and
         SFNT.slice(file, final, count) == :binary.copy(<<0>>, count),
       do: count
  end

  defp terminal_padding(_, _, _), do: nil

  defp stream_descriptor(file, offset, length, expected) do
    in_bounds = length > 0 and offset + length <= byte_size(file)
    window = if in_bounds, do: window(file, offset)

    %{
      offset: offset,
      compressed_length: length,
      expected_decompressed_length: expected,
      compression: :brotli,
      compression_ratio: ratio(length, expected),
      valid: in_bounds and is_integer(window),
      range_valid: in_bounds,
      header_valid: is_integer(window),
      window_bits: window,
      window_size: if(is_integer(window), do: bsl(1, window) - 16),
      decoded: false
    }
  end

  defp metadata_descriptor(
         %{metadata_offset: 0, metadata_length: 0, metadata_original_length: 0},
         _
       ),
       do: nil

  defp metadata_descriptor(h, valid) do
    %{
      offset: h.metadata_offset,
      compressed_length: h.metadata_length,
      original_length: h.metadata_original_length,
      compression: :brotli,
      compression_ratio: ratio(h.metadata_length, h.metadata_original_length),
      valid: valid,
      decoded: false,
      properties: nil
    }
  end

  defp metadata(
         _,
         %{metadata_offset: 0, metadata_length: 0, metadata_original_length: 0},
         finish
       ),
       do: {nil, finish, []}

  defp metadata(file, h, finish) do
    offset = h.metadata_offset
    limit = offset + h.metadata_length

    valid =
      valid_block?(file, offset, h.metadata_length, finish) and h.metadata_original_length > 0 and
        (h.private_offset == 0 or limit <= h.private_offset)

    window = if valid, do: window(file, offset)
    valid = valid and is_integer(window)
    warnings = if valid, do: [], else: [:invalid_woff2_metadata_block]
    {Map.put(metadata_descriptor(h, valid), :window_bits, window), max(finish, limit), warnings}
  end

  defp private_descriptor(%{private_offset: 0, private_length: 0}, _), do: nil

  defp private_descriptor(h, valid),
    do: %{offset: h.private_offset, length: h.private_length, valid: valid}

  defp private(_, %{private_offset: 0, private_length: 0}, finish), do: {nil, finish, []}

  defp private(file, h, finish) do
    valid =
      valid_block?(file, h.private_offset, h.private_length, finish) and
        h.private_offset + h.private_length == byte_size(file)

    warnings = if valid, do: [], else: [:invalid_woff2_private_block]
    {private_descriptor(h, valid), max(finish, h.private_offset + h.private_length), warnings}
  end

  defp valid_block?(file, offset, length, finish) do
    padding = rem(4 - rem(finish, 4), 4)

    offset == finish + padding and length > 0 and offset + length <= byte_size(file) and
      SFNT.slice(file, finish, padding) == :binary.copy(<<0>>, padding)
  end

  # RFC 7932 section 9.1: WBITS is stored LSB-first in the first byte.
  # This is a header descriptor only, never a claim of stream validity.
  defp window(file, offset) do
    case SFNT.slice(file, offset, 1) do
      <<byte>> -> window_bits(byte)
      _ -> nil
    end
  end

  defp window_bits(byte) when band(byte, 1) == 0, do: 16
  defp window_bits(byte) when band(byte, 15) != 1, do: 17 + bsr(band(byte, 15), 1)
  defp window_bits(byte) when band(byte, 127) == 1, do: 17
  defp window_bits(byte) when band(byte, 127) == 17, do: nil
  defp window_bits(byte), do: 8 + bsr(band(byte, 127), 4)

  defp totals(tables, collection, h, inventory_complete) do
    original = Enum.sum(Enum.map(tables, & &1.original_length))
    stream = Enum.sum(Enum.map(tables, & &1.stream_length))
    aligned = Enum.sum(Enum.map(tables, &align(&1.original_length)))
    reference = if inventory_complete, do: sfnt_reference(tables, collection, aligned)

    %{
      original_table_bytes: original,
      stream_table_bytes: stream,
      transformed_table_count: Enum.count(tables, & &1.transformed),
      untransformed_table_count: Enum.count(tables, &(!&1.transformed)),
      inventory_complete: inventory_complete,
      reconstructed_size_reference: reference,
      declared_size_matches_reference: if(inventory_complete, do: h.total_sfnt_size == reference),
      compressed_to_stream_ratio: ratio(h.total_compressed_size, stream),
      compressed_to_original_ratio: ratio(h.total_compressed_size, original),
      container_ratio: ratio(h.length, h.total_sfnt_size)
    }
  end

  defp sfnt_reference(tables, nil, aligned), do: 12 + length(tables) * 16 + aligned

  defp sfnt_reference(_, collection, aligned) do
    ttc_header =
      12 + collection.font_count * 4 + if(collection.version == 0x20000, do: 12, else: 0)

    directories = Enum.sum(Enum.map(collection.fonts, &(12 + &1.table_count * 16)))
    ttc_header + directories + aligned
  end

  defp align(n), do: n + rem(4 - rem(n, 4), 4)
  defp ratio(_, 0), do: nil
  defp ratio(a, b), do: a / b
end
