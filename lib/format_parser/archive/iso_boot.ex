defmodule FormatParser.Archive.ISOBoot do
  @moduledoc "Bounded El Torito boot catalog descriptors; never follows or executes boot images."
  import Bitwise
  alias FormatParser.Archive.{ISOFields, ZIPFields}
  @catalog_limit 8192
  @sector 2048

  @doc "Validates an El Torito catalog and inventories boot entry descriptors."
  @spec parse(binary(), non_neg_integer(), non_neg_integer()) :: map()
  def parse(file, lba, volume_bytes) do
    offset = lba * @sector
    size = min(@catalog_limit, min(byte_size(file), volume_bytes) - offset)

    case ZIPFields.slice(file, offset, size) do
      <<validation::binary-size(32), default::binary-size(32), rest::binary>> ->
        with {:ok, info} <- validation(validation),
             {:ok, entry} <- entry(default, info.platform_id, file, volume_bytes) do
          {sections, warnings} = sections(rest, file, volume_bytes, 254, [])

          %{
            catalog_lba: lba,
            catalog_offset: offset,
            validation: info,
            default_entry: entry,
            sections: sections,
            valid: warnings == [],
            warnings: warnings
          }
        else
          _ ->
            %{
              catalog_lba: lba,
              catalog_offset: offset,
              valid: false,
              warnings: [:invalid_iso_boot_catalog]
            }
        end

      _ ->
        %{
          catalog_lba: lba,
          catalog_offset: offset,
          valid: false,
          warnings: [:truncated_iso_boot_catalog]
        }
    end
  end

  defp validation(<<1, platform, 0::16, id::binary-size(24), crc::little-16, 0x55, 0xAA>> = bytes) do
    sum = Enum.sum(for <<word::little-16 <- bytes>>, do: word)

    if band(sum, 0xFFFF) == 0 do
      {:ok,
       %{
         platform_id: platform,
         platform: platform(platform),
         identifier: ISOFields.text(id, :iso9660),
         checksum: crc,
         checksum_valid: true
       }}
    else
      :error
    end
  end

  defp validation(_), do: :error

  defp entry(
         <<indicator, media, segment::little-16, system, _, count::little-16, rba::little-32,
           _::binary-size(20)>>,
         platform,
         file,
         volume_bytes
       )
       when indicator in [0, 0x88] do
    offset = rba * @sector
    bytes = count * 512

    {:ok,
     %{
       bootable: indicator == 0x88,
       platform_id: platform,
       platform: platform(platform),
       media_type: media_type(band(media, 15)),
       media_type_raw: media,
       load_segment: segment,
       effective_load_segment: if(segment == 0, do: 0x07C0, else: segment),
       system_type: system,
       sector_count_512: count,
       declared_load_bytes: bytes,
       image_lba: rba,
       image_offset: offset,
       load_extent_in_bounds: offset + bytes <= min(byte_size(file), volume_bytes)
     }}
  end

  defp entry(_, _, _, _), do: :error

  defp platform(id),
    do: Map.get(%{0 => :x86, 1 => :powerpc, 2 => :macintosh, 0xEF => :efi}, id, :unknown)

  defp media_type(id),
    do:
      Map.get(
        %{
          0 => :no_emulation,
          1 => :floppy_1200k,
          2 => :floppy_1440k,
          3 => :floppy_2880k,
          4 => :hard_disk
        },
        id,
        :unknown
      )

  defp sections(<<>>, _, _, _, acc), do: {Enum.reverse(acc), []}
  defp sections(<<0::256, _::binary>>, _, _, _, acc), do: {Enum.reverse(acc), []}

  defp sections(_, _, _, left, acc) when left <= 0,
    do: {Enum.reverse(acc), [:iso_boot_catalog_limit]}

  defp sections(
         <<indicator, platform, count::little-16, id::binary-size(28), rest::binary>>,
         file,
         volume_bytes,
         left,
         acc
       )
       when indicator in [0x90, 0x91] and count <= left do
    case section_entries(rest, count, platform, file, volume_bytes, []) do
      {:ok, entries, tail} ->
        item = %{
          platform_id: platform,
          platform: platform(platform),
          identifier: ISOFields.text(id, :iso9660),
          final: indicator == 0x91,
          declared_entries: count,
          entries: entries
        }

        if item.final,
          do: {Enum.reverse([item | acc]), []},
          else: sections(tail, file, volume_bytes, left - count - 1, [item | acc])

      _ ->
        {Enum.reverse(acc), [:invalid_iso_boot_section]}
    end
  end

  defp sections(_, _, _, _, acc), do: {Enum.reverse(acc), [:invalid_iso_boot_section_header]}

  defp section_entries(bytes, 0, _, _, _, acc), do: {:ok, Enum.reverse(acc), bytes}

  defp section_entries(
         <<0x44, flags, _::binary-size(30), rest::binary>>,
         count,
         platform,
         file,
         volume,
         acc
       ),
       do:
         section_entries(rest, count - 1, platform, file, volume, [
           %{type: :selection_extension, flags: flags, continued: band(flags, 32) != 0} | acc
         ])

  defp section_entries(
         <<record::binary-size(32), rest::binary>>,
         count,
         platform,
         file,
         volume,
         acc
       ) do
    with {:ok, entry} <- entry(record, platform, file, volume),
         do: section_entries(rest, count - 1, platform, file, volume, [entry | acc])
  end

  defp section_entries(_, _, _, _, _, _), do: :error
end
