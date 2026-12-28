defmodule FormatParser.Font.FON do
  @moduledoc """
  Windows resource-only NE font libraries with bounded FNT/FONTDIR
  metadata. Requires actual readable font resources rather than MZ magic
  alone. Executable code and unrelated resources are never inspected.
  """
  alias FormatParser.Font
  alias FormatParser.Font.{FNT, FONNE, SFNT}
  @max_fonts 256
  @max_font_bytes 8 * 1024 * 1024
  @max_dir_bytes 1024 * 1024

  @doc "Parses a resource-only MZ/NE library if at least one valid FNT font is found."
  @spec parse(binary()) :: Font.t() | {:error, binary()}
  def parse(file) do
    with {:ok, header, resources, resource_warnings} <- FONNE.parse(file),
         fonts = Enum.filter(resources, &(&1.kind == :font)),
         directories = Enum.filter(resources, &(&1.kind == :font_directory)),
         {faces, font_warnings} <- read_fonts(file, fonts),
         true <- Enum.any?(faces, &recognized_font?/1) do
      {directory, dir_warnings} = read_directories(file, directories)

      warnings =
        Enum.uniq(
          resource_warnings ++ font_warnings ++ dir_warnings ++ match_warnings(faces, directory)
        )

      %Font{
        format: :fon,
        intrinsics: %{
          ne: header,
          font_resources: faces,
          font_directories: directory,
          font_count: Enum.count(faces, &is_map(&1.font)),
          declared_font_resource_count: length(fonts),
          directory_resource_count: length(directories),
          other_resource_count: Enum.count(resources, &(&1.kind == :other)),
          complete: warnings == [],
          warnings: warnings
        }
      }
    else
      _ -> {:error, file}
    end
  end

  defp recognized_font?(%{font: %{face: face, glyph_inventory: inventory}}),
    do: (is_binary(face) and face != "") or is_map(inventory)

  defp recognized_font?(_), do: false

  defp read_fonts(file, resources) do
    {faces, warnings} =
      Enum.map_reduce(Enum.take(resources, @max_fonts), [], fn resource, acc ->
        {font, issues} = font(file, resource)
        value = Map.put(resource, :font, font)
        {value, Enum.map(issues, &{resource.id || resource.name, &1}) ++ acc}
      end)

    warnings = if length(resources) > @max_fonts, do: [:fon_font_limit | warnings], else: warnings
    {faces, warnings}
  end

  defp font(file, %{valid: true, offset: offset, length: size}) when size <= @max_font_bytes,
    do: FNT.parse(SFNT.slice(file, offset, size))

  defp font(_, %{valid: true}), do: {nil, [:fon_font_resource_size_limit]}
  defp font(_, _), do: {nil, []}

  defp read_directories(file, resources) do
    {items, {warnings, _remaining}} =
      Enum.map_reduce(Enum.take(resources, @max_fonts), {[], @max_fonts}, fn resource,
                                                                             {acc, budget} ->
        {value, issues, budget} = directory(file, resource, budget)
        {Map.put(resource, :directory, value), {issues ++ acc, budget}}
      end)

    warnings =
      if length(resources) > @max_fonts,
        do: [:fon_font_directory_limit | warnings],
        else: warnings

    {items, warnings}
  end

  defp directory(file, %{valid: true, offset: offset, length: size}, budget)
       when size <= @max_dir_bytes do
    case SFNT.slice(file, offset, size) do
      <<count::little-16, rest::binary>> when count in 1..@max_fonts and count <= budget ->
        {entries, issues} = directory_entries(rest, count, [])
        {%{declared_count: count, entries: entries}, issues, budget - count}

      _ ->
        {nil, [:invalid_or_limited_fon_font_directory], budget}
    end
  end

  defp directory(_, %{valid: true}, budget), do: {nil, [:fon_font_directory_size_limit], budget}
  defp directory(_, _, budget), do: {nil, [], budget}

  defp directory_entries(_, 0, acc), do: {Enum.reverse(acc), []}

  defp directory_entries(<<ordinal::little-16, rest::binary>>, count, acc) do
    with {:ok, header, <<_reserved::little-32, names::binary>>} <- FNT.common(rest),
         {:ok, device, tail} <- FNT.terminated(names),
         {:ok, face, tail} <- FNT.terminated(tail) do
      entry = %{
        ordinal: ordinal,
        face: face,
        device: if(device == "", do: nil, else: device),
        version: header.version,
        declared_size: header.declared_size,
        point_size: header.point_size,
        pixel_width: header.pixel_width,
        pixel_height: header.pixel_height,
        weight: header.weight,
        charset: header.charset,
        character_count: header.character_count
      }

      directory_entries(tail, count - 1, [entry | acc])
    else
      _ -> {Enum.reverse(acc), [:invalid_fon_font_directory_entry]}
    end
  end

  defp directory_entries(_, _, acc), do: {Enum.reverse(acc), [:truncated_fon_font_directory]}

  defp match_warnings(_, []), do: [:missing_fon_font_directory]

  defp match_warnings(faces, directories) do
    entries =
      Enum.flat_map(directories, fn item ->
        if item.directory, do: item.directory.entries, else: []
      end)

    ids = Enum.map(entries, & &1.ordinal)
    by_id = Map.new(entries, &{&1.ordinal, &1})
    valid = Enum.filter(faces, &(is_map(&1.font) and is_integer(&1.id)))

    warnings =
      for %{id: id, font: font} <- valid, issue <- match_font(id, font, by_id[id]), do: issue

    duplicate =
      if length(ids) != length(Enum.uniq(ids)), do: [:duplicate_fon_directory_ordinal], else: []

    unmatched =
      if Enum.any?(ids, fn id -> not Enum.any?(faces, &(&1.id == id)) end),
        do: [:unmatched_fon_directory_ordinal],
        else: []

    warnings ++ duplicate ++ unmatched
  end

  defp match_font(id, _, nil), do: [{id, :missing_fon_directory_entry}]

  defp match_font(id, font, entry) do
    fields = [
      :version,
      :declared_size,
      :point_size,
      :pixel_width,
      :pixel_height,
      :weight,
      :charset,
      :character_count
    ]

    if Enum.any?(fields, &(font[&1] != entry[&1])) or
         (entry.face != "" and font.face != entry.face),
       do: [{id, :fon_directory_header_mismatch}],
       else: []
  end
end
