defmodule FormatParser.Archive.ISORecord do
  @moduledoc "Bounded ISO 9660 directory record decoder."
  import Bitwise
  alias FormatParser.Archive.ISOFields

  @doc "Reads one directory record with consistent both-endian fields."
  @spec parse(binary(), atom(), non_neg_integer()) :: {:ok, map()} | {:error, atom()}
  def parse(
        <<length, xa, extent::binary-size(8), size::binary-size(8), time::binary-size(7), flags,
          unit, gap, volume::binary-size(4), name_len, rest::binary>> = bytes,
        encoding,
        offset
      )
      when length == byte_size(bytes) and name_len > 0 do
    pad = if rem(name_len, 2) == 0, do: 1, else: 0

    with true <- byte_size(rest) >= name_len + pad,
         <<id::binary-size(name_len), padding::binary-size(pad), system_use::binary>> <- rest,
         true <- padding in [<<>>, <<0>>],
         {:ok, lba} <- ISOFields.both32(extent),
         {:ok, data_length} <- ISOFields.both32(size),
         {:ok, volume_sequence} <- ISOFields.both16(volume),
         {:ok, name} <- ISOFields.identifier(id, encoding, flag?(flags, 2)) do
      {:ok,
       Map.merge(name, %{
         record_offset: offset,
         record_length: length,
         extent_lba: lba,
         data_length: data_length,
         extended_attribute_blocks: xa,
         recorded_at: ISOFields.short_time(time),
         flags: flags,
         hidden: flag?(flags, 1),
         directory: flag?(flags, 2),
         associated: flag?(flags, 4),
         record_format: flag?(flags, 8),
         protection: flag?(flags, 16),
         reserved_flags: band(flags, 0x60),
         multi_extent: flag?(flags, 128),
         file_unit_size: unit,
         interleave_gap_size: gap,
         volume_sequence_number: volume_sequence,
         system_use: system_use
       })}
    else
      _ -> {:error, :invalid_iso_directory_record_fields}
    end
  end

  def parse(_, _, _), do: {:error, :invalid_or_truncated_iso_directory_record}
  defp flag?(flags, mask), do: band(flags, mask) != 0
end
