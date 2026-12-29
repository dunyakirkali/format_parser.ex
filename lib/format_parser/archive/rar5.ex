defmodule FormatParser.Archive.RAR5 do
  @moduledoc "RAR5 header parsing, with bounded extra records and verified header CRCs."
  import Bitwise
  import FormatParser.Archive.RARFields
  alias FormatParser.Archive.{RAR5Extras, ZIPFields}

  @doc "Reads one RAR5 block at its declared offset."
  @spec block(binary(), non_neg_integer()) :: {:ok, map()} | {:error, atom()}
  def block(file, offset) do
    with <<crc::little-32, bytes::binary>> <-
           ZIPFields.slice(file, offset, byte_size(file) - offset),
         {:ok, size, rest} when size > 0 <- vint(bytes, 3),
         {:ok, body, _} <- take(rest, size) do
      length = byte_size(bytes) - byte_size(rest) + size
      raw = binary_part(bytes, 0, length)

      if :erlang.crc32(raw) == crc do
        decode(body, %{
          offset: offset,
          header_size: length + 4,
          header_crc: crc,
          header_crc_valid: true
        })
      else
        {:error, :invalid_rar_header_crc}
      end
    else
      _ -> {:error, :truncated_or_invalid_rar_header}
    end
  end

  defp decode(body, block) do
    with {:ok, id, rest} <- vint(body),
         {:ok, flags, rest} <- vint(rest),
         {:ok, extra_size, rest} <- optional(rest, flags, 1),
         {:ok, data_size, rest} <- optional(rest, flags, 2),
         size = extra_size || 0,
         {:ok, fields, extra} <- take(rest, byte_size(rest) - size) do
      type =
        Map.get(
          %{1 => :main, 2 => :file, 3 => :service, 4 => :encryption, 5 => :end},
          id,
          :unknown
        )

      {extras, warnings} = RAR5Extras.parse(extra, type)
      details = details(type, fields)

      {:ok,
       Map.merge(block, %{
         type: type,
         type_id: id,
         flags: flags,
         data_size: data_size || 0,
         skip_unknown: flag?(flags, 4),
         split_before: flag?(flags, 8),
         split_after: flag?(flags, 16),
         dependent: flag?(flags, 32),
         preserve: flag?(flags, 64),
         details: details,
         extras: extras,
         warnings: warnings
       })}
    else
      _ -> {:error, :invalid_rar_header_fields}
    end
  end

  defp details(:main, bytes) do
    with {:ok, flags, rest} <- vint(bytes), {:ok, volume, _} <- optional(rest, flags, 2) do
      %{
        flags: flags,
        volume: flag?(flags, 1),
        volume_number: volume || if(flag?(flags, 1), do: 0),
        solid: flag?(flags, 4),
        recovery: flag?(flags, 8),
        locked: flag?(flags, 16)
      }
    else
      _ -> %{invalid: true}
    end
  end

  defp details(type, bytes) when type in [:file, :service], do: file_details(bytes)
  defp details(:encryption, bytes), do: RAR5Extras.encryption(bytes, false)

  defp details(:end, bytes) do
    case vint(bytes) do
      {:ok, flags, _} -> %{flags: flags, next_volume: flag?(flags, 1)}
      _ -> %{invalid: true}
    end
  end

  defp details(_, _), do: %{}

  defp file_details(bytes) do
    with {:ok, flags, rest} <- vint(bytes),
         {:ok, size, rest} <- vint(rest),
         {:ok, attrs, rest} <- vint(rest),
         {:ok, modified, rest} <- fixed(rest, flags, 2),
         {:ok, crc, rest} <- fixed(rest, flags, 4),
         {:ok, comp, rest} <- vint(rest),
         {:ok, host, rest} <- vint(rest),
         {:ok, name, tail} <- string(rest) do
      platform = Map.get(%{0 => :windows, 1 => :unix}, host, :unknown)

      %{
        flags: flags,
        uncompressed_size: if(!flag?(flags, 8), do: size),
        declared_uncompressed_size: size,
        attributes: attributes(attrs, platform, flag?(flags, 1)),
        modified_at: if(modified, do: ZIPFields.unix_time(modified)),
        crc32: crc,
        compression: compression(comp),
        host_os: platform,
        host_os_id: host,
        name: name,
        path_issues: path_issues(name),
        unrecognized_field_bytes: byte_size(tail)
      }
    else
      _ -> %{invalid: true}
    end
  end

  defp fixed(bytes, flags, mask) when band(flags, mask) == 0, do: {:ok, nil, bytes}
  defp fixed(<<value::little-32, tail::binary>>, _, _), do: {:ok, value, tail}
  defp fixed(_, _, _), do: :error

  defp compression(raw) do
    version = band(raw, 63)
    exponent = band(bsr(raw, 10), 31)
    base = bsl(131_072, exponent)
    fractional = if version == 1, do: div(base * band(bsr(raw, 15), 31), 32), else: 0

    %{
      raw: raw,
      algorithm_version: version,
      method_id: band(bsr(raw, 7), 7),
      method: method(band(bsr(raw, 7), 7)),
      solid: flag?(raw, 64),
      dictionary_size:
        if((version == 0 and exponent <= 15) or (version == 1 and exponent <= 23),
          do: base + fractional
        ),
      legacy_algorithm: version == 1 and flag?(raw, 0x100000)
    }
  end
end
