defmodule FormatParser.Archive.ZIPEnd do
  @moduledoc """
  Bounded ZIP end-of-central-directory and ZIP64 locator/record reader.
  Offsets on unavailable split disks are retained as descriptors only.
  """
  alias FormatParser.Archive.ZIPFields
  @max_eocd_scan 65_557
  @max_zip64_record 1024 * 1024

  @doc "Finds a final EOCD in the legal comment window and resolves ZIP64 when available."
  @spec parse(binary()) :: {:ok, map(), list()} | :error
  def parse(file) do
    start = max(0, byte_size(file) - @max_eocd_scan)
    data = binary_part(file, start, byte_size(file) - start)

    selected =
      data
      |> :binary.matches(<<"PK", 5, 6>>)
      |> Enum.reverse()
      |> Enum.reduce(nil, fn {position, _}, best -> choose(file, start + position, best) end)
      |> case do
        {_, result} -> result
        nil -> nil
      end

    case selected do
      {:ok, header, warnings} ->
        {comment, encoding, _} = ZIPFields.text(header.raw_comment, false)

        {:ok,
         header
         |> Map.delete(:raw_comment)
         |> Map.merge(%{comment: comment, comment_encoding: encoding}), warnings}

      _ ->
        :error
    end
  end

  defp candidate(file, position) do
    case ZIPFields.slice(file, position, byte_size(file) - position) do
      <<"PK", 5, 6, disk::little-16, directory_disk::little-16, disk_entries::little-16,
        entries::little-16, size::little-32, offset::little-32, comment_length::little-16,
        comment::binary>>
      when byte_size(comment) == comment_length ->
        legacy = %{
          disk: disk,
          directory_disk: directory_disk,
          disk_entry_count: disk_entries,
          entry_count: entries,
          directory_size: size,
          directory_offset: offset
        }

        {effective, zip64, limit, warnings} = extended(file, position, legacy)
        warnings = warnings ++ directory_warnings(effective, limit)

        split =
          effective.disk != 0 or effective.directory_disk != 0 or
            effective.disk_entry_count != effective.entry_count or
            (zip64 && zip64.total_disks > 1)

        header =
          Map.merge(effective, %{
            eocd_offset: position,
            directory_end_limit: limit,
            legacy: legacy,
            zip64: zip64,
            split: split == true,
            total_disks: total_disks(effective, zip64),
            comment_length: comment_length,
            raw_comment: comment
          })

        {:ok, header, warnings}

      _ ->
        :error
    end
  end

  defp total_disks(_, %{total_disks: count}), do: count
  defp total_disks(%{disk: disk}, _) when is_integer(disk), do: disk + 1
  defp total_disks(_, _), do: nil

  # Prefer a candidate backed by an actual central header over signatures
  # embedded inside an archive comment. Limit candidates to the final legal window.
  defp choose(file, position, best) do
    case candidate(file, position) do
      {:ok, header, warnings} = result ->
        score = score(file, header, warnings)

        case best do
          {previous, _} when previous >= score -> best
          _ -> {score, result}
        end

      :error ->
        best
    end
  end

  defp score(file, h, []) do
    cond do
      h.directory_disk != h.disk -> 1
      h.entry_count == 0 and h.directory_offset == 0 and h.directory_size == 0 -> 3
      ZIPFields.slice(file, h.directory_offset, 4) in [<<"PK", 1, 2>>, <<"PK", 6, 8>>] -> 3
      true -> 2
    end
  end

  defp score(_, _, _), do: 0

  defp extended(file, position, legacy) do
    case ZIPFields.slice(file, position - 20, 20) do
      <<"PK", 6, 7, disk::little-32, offset::little-64, total_disks::little-32>> ->
        locator = %{
          locator_offset: position - 20,
          record_disk: disk,
          record_offset: offset,
          total_disks: total_disks
        }

        zip64(file, position - 20, legacy, locator)

      _ ->
        issues = if sentinel?(legacy), do: [:missing_zip64_locator], else: []
        {clear_sentinels(legacy), nil, position, issues}
    end
  end

  defp zip64(file, locator_offset, legacy, locator) do
    case record(file, locator_offset, locator, legacy) do
      {:ok, values, fields} ->
        warnings = consistency(legacy, values, locator)
        {values, Map.merge(locator, fields), locator.record_offset, warnings}

      :error ->
        {clear_sentinels(legacy), Map.put(locator, :record_available, false), locator_offset,
         [:unavailable_or_invalid_zip64_eocd]}
    end
  end

  defp record(file, limit, locator, legacy) do
    same_disk = locator.record_disk == legacy.disk or legacy.disk == 0xFFFF

    with true <- same_disk,
         <<"PK", 6, 6, size::little-64, made::little-16, needed::little-16, disk::little-32,
           dir_disk::little-32, disk_entries::little-64, entries::little-64,
           directory_size::little-64, directory_offset::little-64>> <-
           ZIPFields.slice(file, locator.record_offset, 56),
         true <- size in 44..@max_zip64_record and locator.record_offset + size + 12 == limit,
         true <- disk == locator.record_disk do
      values = %{
        disk: disk,
        directory_disk: dir_disk,
        disk_entry_count: disk_entries,
        entry_count: entries,
        directory_size: directory_size,
        directory_offset: directory_offset
      }

      fields = %{
        record_available: true,
        record_size: size + 12,
        version_made_by: ZIPFields.version(made),
        version_needed: ZIPFields.version(needed),
        extensible_data_length: size - 44
      }

      {:ok, values, fields}
    else
      _ -> :error
    end
  end

  defp consistency(legacy, actual, locator) do
    mismatch =
      Enum.any?(legacy, fn {key, value} -> not sentinel?(key, value) and value != actual[key] end)

    checks = [
      {mismatch, :zip64_eocd_legacy_mismatch},
      {locator.total_disks == 0 or actual.disk >= locator.total_disks, :invalid_zip64_disk_count}
    ]

    for {true, warning} <- checks, do: warning
  end

  defp sentinel?(legacy), do: Enum.any?(legacy, fn {key, value} -> sentinel?(key, value) end)

  defp sentinel?(key, value)
       when key in [:disk, :directory_disk, :disk_entry_count, :entry_count], do: value == 0xFFFF

  defp sentinel?(_, value), do: value == 0xFFFFFFFF

  defp clear_sentinels(legacy),
    do:
      Map.new(legacy, fn {key, value} ->
        {key, if(sentinel?(key, value), do: nil, else: value)}
      end)

  defp directory_warnings(h, limit) do
    checks = [
      {not is_integer(h.directory_offset) or not is_integer(h.directory_size),
       :unresolved_zip_directory_size},
      {is_integer(h.disk) and is_integer(h.directory_disk) and h.directory_disk > h.disk,
       :invalid_zip_disk_numbers},
      {is_integer(h.disk_entry_count) and is_integer(h.entry_count) and
         h.disk_entry_count > h.entry_count, :invalid_zip_entry_counts},
      {h.disk == 0 and h.directory_disk == 0 and h.disk_entry_count != h.entry_count,
       :invalid_zip_single_disk_counts},
      {not directory_extent?(h, limit), :invalid_zip_directory_extent}
    ]

    for {true, warning} <- checks, do: warning
  end

  defp directory_extent?(%{disk: disk, directory_disk: directory_disk}, _)
       when is_integer(disk) and is_integer(directory_disk) and directory_disk < disk, do: true

  defp directory_extent?(%{directory_offset: offset, directory_size: size}, limit)
       when is_integer(offset) and is_integer(size),
       do: offset + size == limit

  defp directory_extent?(_, _), do: false
end
