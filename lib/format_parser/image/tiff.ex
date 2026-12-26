defmodule FormatParser.Image.TIFF do
  @moduledoc """
  Reads classic TIFF and BigTIFF image directories without decoding pixels.
  Retains typed entries, raw bytes, linked pages and nested metadata directories.
  Recognizes existing Canon CR2 and Nikon NEF conventions; RAW-specific proprietary
  blocks are not decoded. See the TIFF metadata guide for coverage and limits.
  """
  alias FormatParser.Image
  alias FormatParser.Metadata.{Exif, GeoTIFF, ICC, IPTC}

  @doc "Parses a TIFF-family binary into an image with bounded metadata."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(file) do
    case Exif.parse(file) do
      {:ok, %{directories: [%{kind: :ifd0} = first | _]} = metadata} ->
        to_image(file, first, metadata)

      {:ok, metadata} ->
        %Image{format: :tif, intrinsics: Map.merge(metadata, %{page_offsets: [], page_count: 0})}

      {:error, _} ->
        {:error, file}
    end
  end

  defp to_image(file, first, metadata) do
    fields = index(first.entries)
    format = format(file, fields, metadata.directories)
    directories = Enum.map(metadata.directories, &add_profiles(&1, metadata.byte_order))
    pages = page_offsets(first.offset, Map.new(directories, &{&1.offset, &1}), [])

    intrinsics =
      Map.merge(metadata, %{
        directories: directories,
        page_offsets: pages,
        page_count: length(pages)
      })

    intrinsics =
      if format == :tif, do: intrinsics, else: Map.merge(intrinsics, raw_intrinsics(fields))

    %Image{
      format: format,
      width_px: scalar(fields, :image_width),
      height_px: scalar(fields, :image_length),
      intrinsics: intrinsics
    }
  end

  defp format(<<"II", 42::little-16, _::32, "CR", 2, 0, _::binary>>, _, _), do: :cr2

  defp format(_, fields, directories) do
    # NEF has no unambiguous magic. Require Nikon Make AND a RAW image
    # directory (CFA, linear RAW, or Nikon's private compression).
    if nikon?(value(fields, :make)) and Enum.any?(directories, &raw_directory?/1),
      do: :nef,
      else: :tif
  end

  defp nikon?(make) when is_binary(make) do
    String.valid?(make) and String.starts_with?(String.upcase(make), "NIKON")
  end

  defp nikon?(_), do: false

  defp raw_directory?(%{kind: kind, entries: entries}) when kind in [:ifd0, :ifd1, :sub_ifd] do
    fields = index(entries)

    value(fields, :compression) == 34_713 or
      value(fields, :photometric_interpretation) in [32_803, 34_892]
  end

  defp raw_directory?(_), do: false

  defp raw_intrinsics(fields) do
    %{
      preview_offset: value(fields, :strip_offsets),
      preview_byte_count: value(fields, :strip_byte_counts),
      model: raw(fields, :model) || "",
      date_time: raw(fields, :date_time) || ""
    }
  end

  defp index(entries), do: Map.new(entries, &{&1.name, &1})
  defp value(fields, name), do: get_in(fields, [name, :value])
  defp raw(fields, name), do: get_in(fields, [name, :raw_data])

  defp scalar(fields, name) do
    case value(fields, name) do
      n when is_integer(n) and n > 0 -> n
      _ -> nil
    end
  end

  defp page_offsets(0, _, acc), do: Enum.reverse(acc)

  defp page_offsets(offset, directories, acc) do
    case Map.pop(directories, offset) do
      {%{kind: kind, next_offset: next}, remaining} when kind in [:ifd0, :ifd1] ->
        page_offsets(next, remaining, [offset | acc])

      _ ->
        Enum.reverse(acc)
    end
  end

  defp add_profiles(directory, endian) do
    profiles =
      Enum.flat_map(directory.entries, fn
        %{name: :xmp, raw_data: data} ->
          [%{type: :xmp, data: data}]

        %{name: :icc_profile, raw_data: data} ->
          [%{type: :icc, decoded: ICC.parse(data)}]

        %{name: :photoshop_resources, raw_data: data} ->
          [%{type: :photoshop, decoded: IPTC.resources(data)}]

        %{name: :iptc, raw_data: data, type: type} ->
          [%{type: :iptc, decoded: parse_iptc(data, type, endian)}]

        _ ->
          []
      end)

    profiles =
      case GeoTIFF.parse(directory.entries) do
        nil -> profiles
        decoded -> profiles ++ [%{type: :geotiff, decoded: decoded}]
      end

    Map.put(directory, :profiles, profiles)
  end

  # TIFF IPTC can be an IIM byte stream or LONG words in TIFF byte order.
  # Prefer the literal form when it parses cleanly; otherwise try word order.
  defp parse_iptc(data, 4, :little) do
    literal = IPTC.datasets(data, :word_padded)
    swapped = for <<word::little-32 <- data>>, into: <<>>, do: <<word::32>>
    reordered = IPTC.datasets(swapped, :word_padded)

    cond do
      literal.warnings == [] -> literal
      reordered.warnings == [] -> reordered
      length(reordered.datasets) > length(literal.datasets) -> reordered
      true -> literal
    end
  end

  defp parse_iptc(data, 4, _), do: IPTC.datasets(data, :word_padded)
  defp parse_iptc(data, _, _), do: IPTC.datasets(data)
end
