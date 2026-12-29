defmodule FormatParser.Archive.ISOVolume do
  @moduledoc "Bounded sector-16 ISO 9660 volume descriptor inventory."
  alias FormatParser.Archive.{ISOFields, ISORecord, ZIPFields}
  @sector 2048
  @limit 64

  @doc "Reads a descriptor set through its first terminator."
  @spec parse(binary()) :: {list(), list()}
  def parse(file), do: descriptors(file, 16, @limit, [], [])

  defp descriptors(_, _, 0, acc, warnings),
    do: {Enum.reverse(acc), Enum.reverse([:iso_descriptor_limit | warnings])}

  defp descriptors(file, sector, left, acc, warnings) do
    offset = sector * @sector

    case ZIPFields.slice(file, offset, @sector) do
      <<type, "CD001", version, _::binary>> = bytes ->
        descriptor = decode(bytes, type, version, offset)

        warnings =
          if descriptor.valid, do: warnings, else: [:invalid_iso_volume_descriptor | warnings]

        if type == 255 and version == 1,
          do: {Enum.reverse([descriptor | acc]), Enum.reverse(warnings)},
          else: descriptors(file, sector + 1, left - 1, [descriptor | acc], warnings)

      _ ->
        {Enum.reverse(acc),
         Enum.reverse([:missing_or_truncated_iso_descriptor_terminator | warnings])}
    end
  end

  defp decode(bytes, type, version, offset) do
    base = %{type_id: type, version: version, offset: offset, sector: div(offset, @sector)}
    details = details(bytes, type, version, offset)
    Map.merge(base, details)
  end

  defp details(bytes, 1, 1, offset), do: volume(bytes, :primary, :iso9660, offset)

  defp details(bytes, 2, version, offset) when version in [1, 2] do
    {encoding, level} = joliet(bytes)
    type = if version == 2, do: :enhanced, else: :supplementary
    Map.put(volume(bytes, type, encoding, offset), :joliet_level, level)
  end

  defp details(bytes, 0, 1, _) do
    system = ISOFields.text(binary_part(bytes, 7, 32), :iso9660)
    ident = ISOFields.text(binary_part(bytes, 39, 32), :iso9660)
    <<catalog::little-32>> = binary_part(bytes, 71, 4)

    %{
      type: :boot,
      valid: true,
      boot_system_identifier: system,
      boot_identifier: ident,
      el_torito_catalog_lba: if(system == "EL TORITO SPECIFICATION", do: catalog)
    }
  end

  defp details(bytes, 3, 1, _) do
    with {:ok, location} <- ISOFields.both32(binary_part(bytes, 72, 8)),
         {:ok, size} <- ISOFields.both32(binary_part(bytes, 80, 8)) do
      %{
        type: :partition,
        valid: true,
        system_identifier: ISOFields.text(binary_part(bytes, 8, 32), :iso9660),
        partition_identifier: ISOFields.text(binary_part(bytes, 40, 32), :iso9660),
        partition_location: location,
        partition_size: size
      }
    else
      _ -> %{type: :partition, valid: false}
    end
  end

  defp details(_, 255, 1, _), do: %{type: :terminator, valid: true}

  defp details(_, type, version, _),
    do: %{type: :unknown, valid: version == 1 and type not in [0, 1, 2, 3, 255]}

  defp joliet(bytes) do
    case binary_part(bytes, 88, 3) do
      "%/@" -> {:joliet, 1}
      "%/C" -> {:joliet, 2}
      "%/E" -> {:joliet, 3}
      _ -> {:unknown, nil}
    end
  end

  defp volume(bytes, type, encoding, offset) do
    base =
      Map.merge(identifiers(bytes, encoding), %{
        type: type,
        encoding: encoding,
        volume_flags: :binary.at(bytes, 7),
        file_structure_version: :binary.at(bytes, 881),
        dates: dates(bytes),
        escape_sequences_hex:
          if(type != :primary, do: Base.encode16(binary_part(bytes, 88, 32), case: :lower))
      })

    with {:ok, numeric} <- numeric(bytes),
         {:ok, root} <- ISORecord.parse(binary_part(bytes, 156, 34), encoding, offset + 156),
         true <- root.directory and root.special == :self do
      Map.merge(base, Map.merge(numeric, %{valid: true, root: Map.delete(root, :system_use)}))
    else
      _ -> Map.merge(base, %{valid: false, error: :invalid_iso_both_endian_or_root_fields})
    end
  end

  defp numeric(bytes) do
    with {:ok, volume_size} when volume_size > 0 <- ISOFields.both32(binary_part(bytes, 80, 8)),
         {:ok, set_size} when set_size > 0 <- ISOFields.both16(binary_part(bytes, 120, 4)),
         {:ok, sequence} when sequence > 0 and sequence <= set_size <-
           ISOFields.both16(binary_part(bytes, 124, 4)),
         {:ok, block} when block in [512, 1024, 2048] <-
           ISOFields.both16(binary_part(bytes, 128, 4)),
         {:ok, path_size} <- ISOFields.both32(binary_part(bytes, 132, 8)) do
      <<l::little-32, opt_l::little-32, m::big-32, opt_m::big-32>> = binary_part(bytes, 140, 16)

      {:ok,
       %{
         volume_space_size: volume_size,
         volume_bytes: volume_size * block,
         volume_set_size: set_size,
         volume_sequence_number: sequence,
         logical_block_size: block,
         path_table_size: path_size,
         path_table_locations: %{little: l, optional_little: opt_l, big: m, optional_big: opt_m}
       }}
    else
      _ -> :error
    end
  end

  defp identifiers(bytes, encoding) do
    fields = [
      system_identifier: {8, 32},
      volume_identifier: {40, 32},
      volume_set_identifier: {190, 128},
      publisher_identifier: {318, 128},
      preparer_identifier: {446, 128},
      application_identifier: {574, 128},
      copyright_file_identifier: {702, 37},
      abstract_file_identifier: {739, 37},
      bibliographic_file_identifier: {776, 37}
    ]

    Map.new(fields, fn {key, {offset, size}} ->
      {key, ISOFields.text(binary_part(bytes, offset, size), encoding)}
    end)
  end

  defp dates(bytes) do
    Map.new([created: 813, modified: 830, expires: 847, effective: 864], fn {key, offset} ->
      {key, ISOFields.long_time(binary_part(bytes, offset, 17))}
    end)
  end
end
