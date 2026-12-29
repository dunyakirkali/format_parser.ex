defmodule FormatParser.Archive.XZBlock do
  @moduledoc "Validates indexed XZ block framing and exposes bounded filter descriptors."
  import Bitwise
  alias FormatParser.Archive.{XZFields, XZVerify, ZIPFields}

  @doc "Reads a block at its Index-derived offset and optionally verifies its check."
  @spec parse(binary(), non_neg_integer(), map(), map(), non_neg_integer()) ::
          {map(), non_neg_integer()}
  def parse(file, offset, record, stream, budget) do
    base =
      Map.merge(record, %{
        offset: offset,
        end_offset: offset + record.padded_size,
        check_type: stream.check_type
      })

    result =
      with {:ok, header} <- header(file, offset, record.unpadded_size) do
        extent(file, base, header, stream.check_size)
      end

    case result do
      {:ok, block, filters, check} ->
        verify(file, block, filters, check, budget)

      {:error, reason} ->
        {Map.merge(base, %{
           complete: false,
           warnings: [reason],
           verification: :invalid_structure,
           check_valid: nil
         }), budget}
    end
  end

  defp header(file, offset, unpadded) do
    with <<size>> when size > 0 <- ZIPFields.slice(file, offset, 1),
         length = (size + 1) * 4,
         true <- length < unpadded,
         data when is_binary(data) <- ZIPFields.slice(file, offset, length),
         body_size = length - 4,
         <<body::binary-size(body_size), crc::little-32>> <- data do
      if :erlang.crc32(body) == crc,
        do: decode_header(body, length, crc),
        else: {:error, :invalid_xz_block_header_crc}
    else
      _ -> {:error, :invalid_or_truncated_xz_block_header}
    end
  end

  defp decode_header(<<_, flags, rest::binary>>, length, crc) when band(flags, 0x3C) == 0 do
    with {:ok, compressed, rest} <- optional(rest, flags, 0x40),
         {:ok, uncompressed, rest} <- optional(rest, flags, 0x80),
         {:ok, filters, padding} <- filters(rest, band(flags, 3) + 1, []),
         true <- XZFields.zero?(padding) do
      {:ok,
       %{
         header_size: length,
         header_crc32: crc,
         header_crc_valid: true,
         block_flags: flags,
         header_compressed_size: compressed,
         header_uncompressed_size: uncompressed,
         filters: filters,
         header_padding: byte_size(padding)
       }}
    else
      _ -> {:error, :invalid_xz_block_fields}
    end
  end

  defp decode_header(_, _, _), do: {:error, :reserved_xz_block_flags}

  defp optional(bytes, flags, mask) when band(flags, mask) != 0, do: XZFields.vli(bytes)
  defp optional(bytes, _, _), do: {:ok, nil, bytes}

  defp filters(bytes, 0, acc), do: {:ok, Enum.reverse(acc), bytes}

  defp filters(bytes, count, acc) do
    with {:ok, id, rest} when id < 0x4000000000000000 <- XZFields.vli(bytes),
         {:ok, size, rest} when size <= byte_size(rest) <- XZFields.vli(rest) do
      <<props::binary-size(size), tail::binary>> = rest

      filter =
        Map.merge(describe(id, props), %{
          id: id,
          properties_size: size,
          properties: :binary.copy(props)
        })

      filters(tail, count - 1, [filter | acc])
    else
      _ -> :error
    end
  end

  defp describe(0x21, <<prop>>) when prop < 40,
    do: %{
      method: :lzma2,
      dictionary_size: bsl(2 + band(prop, 1), div(prop, 2) + 11),
      properties_valid: true
    }

  defp describe(0x21, <<40>>),
    do: %{method: :lzma2, dictionary_size: 0xFFFFFFFF, properties_valid: true}

  defp describe(0x21, _), do: %{method: :lzma2, properties_valid: false}

  defp describe(3, <<distance>>),
    do: %{method: :delta, delta_distance: distance + 1, properties_valid: true}

  defp describe(3, _), do: %{method: :delta, properties_valid: false}
  defp describe(id, props) when id in 4..11, do: bcj(id, props)
  defp describe(_, _), do: %{method: :unknown, properties_valid: nil}

  defp bcj(id, props) do
    method =
      Map.fetch!(
        %{
          4 => :x86,
          5 => :powerpc,
          6 => :ia64,
          7 => :arm,
          8 => :arm_thumb,
          9 => :sparc,
          10 => :arm64,
          11 => :riscv
        },
        id
      )

    alignment =
      Map.fetch!(%{4 => 1, 5 => 4, 6 => 16, 7 => 4, 8 => 2, 9 => 4, 10 => 4, 11 => 2}, id)

    case props do
      <<>> ->
        %{method: method, start_offset: 0, properties_valid: true}

      <<offset::little-32>> ->
        %{method: method, start_offset: offset, properties_valid: rem(offset, alignment) == 0}

      _ ->
        %{method: method, properties_valid: false}
    end
  end

  defp extent(file, base, header, check_size) do
    compressed = base.unpadded_size - header.header_size - check_size
    data_offset = base.offset + header.header_size
    padding = base.padded_size - base.unpadded_size
    check_offset = data_offset + compressed + padding

    with true <- compressed > 0,
         pad when is_binary(pad) <- ZIPFields.slice(file, data_offset + compressed, padding),
         check when is_binary(check) <- ZIPFields.slice(file, check_offset, check_size) do
      issues = block_issues(base, header, compressed, pad)
      filters = header.filters

      result =
        Map.merge(
          base,
          Map.merge(header, %{
            filters: Enum.map(filters, &Map.delete(&1, :properties)),
            compressed_size: compressed,
            data_offset: data_offset,
            block_padding: padding,
            check_offset: check_offset,
            check_size: check_size,
            check_hex: Base.encode16(check, case: :lower),
            complete: issues == [],
            warnings: issues
          })
        )

      {:ok, result, filters, check}
    else
      _ -> {:error, :invalid_xz_block_extent}
    end
  end

  defp block_issues(base, header, compressed, pad) do
    if(header.header_compressed_size in [nil, compressed],
      do: [],
      else: [:xz_compressed_size_mismatch]
    ) ++
      if(header.header_uncompressed_size in [nil, base.uncompressed_size],
        do: [],
        else: [:xz_uncompressed_size_mismatch]
      ) ++
      if(XZFields.zero?(pad), do: [], else: [:nonzero_xz_block_padding]) ++
      if(Enum.any?(header.filters, &(&1.properties_valid == false)),
        do: [:invalid_xz_filter_properties],
        else: []
      )
  end

  defp verify(_, %{complete: false} = block, _, _, budget),
    do: {Map.merge(block, %{verification: :invalid_structure, check_valid: nil}), budget}

  defp verify(_, %{uncompressed_size: size} = block, _, _, budget)
       when size > budget or size > 524_288,
       do:
         {Map.merge(block, %{
            verification: :output_budget,
            check_valid: nil,
            warnings: [:xz_verification_output_budget]
          }), budget}

  defp verify(_, %{compressed_size: size} = block, _, _, budget) when size > 2_097_152,
    do:
      {Map.merge(block, %{
         verification: :input_budget,
         check_valid: nil,
         warnings: [:xz_verification_input_budget]
       }), budget}

  defp verify(file, block, filters, check, budget) do
    bytes = ZIPFields.slice(file, block.data_offset, block.compressed_size)
    result = XZVerify.verify(bytes, block.uncompressed_size, filters, block.check_type, check)
    issues = verification_issues(result)

    {Map.merge(block, Map.put(result, :warnings, issues)),
     max(0, budget - block.uncompressed_size)}
  end

  defp verification_issues(%{check_valid: false}), do: [:invalid_xz_block_check]

  defp verification_issues(%{verification: :invalid_or_unsupported_data}),
    do: [:invalid_or_unsupported_xz_block_data]

  defp verification_issues(%{verification: :invalid_filter}), do: [:invalid_xz_filter_properties]
  defp verification_issues(%{verification: :invalid_check}), do: [:invalid_xz_block_check]
  defp verification_issues(%{verification: :verification_limit}), do: [:xz_verification_limit]

  defp verification_issues(%{verification: :unsupported_filter}),
    do: [:unsupported_xz_filter_verification]

  defp verification_issues(%{verification: :unsupported_check}), do: [:unsupported_xz_check]
  defp verification_issues(_), do: []
end
