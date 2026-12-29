defmodule FormatParser.Archive.ISO do
  @moduledoc """
  Bounded ISO 9660 / Joliet / Rock Ridge disc metadata. Does not mount the
  image, access external volumes, read file payloads or execute boot code.
  """
  alias FormatParser.Archive
  alias FormatParser.Archive.{ISOBoot, ISODirectory, ISOPathTable, ISOVolume}

  @path_table_budget 4 * 1024 * 1024

  @doc "Reads ISO descriptor and hierarchy metadata from supplied bytes."
  @spec parse(binary()) :: Archive.t()
  def parse(bytes) do
    {descriptors, issues} = ISOVolume.parse(bytes)
    primary = Enum.find(descriptors, &(&1.type == :primary and &1.valid))
    joliet = best_joliet(descriptors)
    {primary_info, budget} = hierarchy(bytes, primary, @path_table_budget)
    {joliet_info, _} = hierarchy(bytes, joliet, budget)
    boot = boot_catalogs(bytes, descriptors, primary)

    warnings =
      Enum.uniq(
        issues ++
          volume_issues(bytes, primary) ++
          hierarchy_issues(primary_info) ++
          hierarchy_issues(joliet_info) ++ Enum.flat_map(boot, & &1.warnings)
      )

    %Archive{
      format: :iso,
      intrinsics: %{
        descriptors: descriptors,
        primary_volume: primary,
        joliet_volume: joliet,
        primary_hierarchy: primary_info,
        joliet_hierarchy: joliet_info,
        boot_catalogs: boot,
        entries: if(primary_info, do: primary_info.entries, else: []),
        statistics: if(primary_info, do: primary_info.statistics),
        complete: warnings == [] and not is_nil(primary_info) and primary_info.complete,
        warnings: warnings,
        file_payloads_read: false,
        boot_images_read: false
      }
    }
  end

  defp best_joliet(descriptors) do
    descriptors
    |> Enum.filter(
      &(&1.type == :supplementary and &1.valid and Map.get(&1, :encoding) == :joliet)
    )
    |> Enum.max_by(& &1.joliet_level, fn -> nil end)
  end

  defp hierarchy(_, nil, budget), do: {nil, budget}

  defp hierarchy(bytes, volume, budget) do
    {table, remaining} = ISOPathTable.parse(bytes, volume, budget)
    result = ISODirectory.parse(bytes, volume)

    {%{
       result
       | warnings: Enum.uniq(result.warnings ++ table.warnings),
         complete: result.complete and table.warnings == []
     }
     |> Map.put(:path_tables, table), remaining}
  end

  defp boot_catalogs(_, _, nil), do: []

  defp boot_catalogs(bytes, descriptors, primary) do
    descriptors
    |> Enum.filter(
      &(&1.type == :boot and is_integer(Map.get(&1, :el_torito_catalog_lba)) and
          &1.el_torito_catalog_lba > 0)
    )
    |> Enum.take(8)
    |> Enum.map(&ISOBoot.parse(bytes, &1.el_torito_catalog_lba, primary.volume_bytes))
  end

  defp volume_issues(_, nil), do: [:missing_valid_iso_primary_volume]

  defp volume_issues(bytes, primary) when primary.volume_bytes > byte_size(bytes),
    do: [:truncated_iso_volume]

  defp volume_issues(_, _), do: []
  defp hierarchy_issues(nil), do: []
  defp hierarchy_issues(info), do: info.warnings
end
