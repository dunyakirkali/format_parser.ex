defmodule FormatParser.Image.HEIF do
  @moduledoc """
  Reads HEIF, HEIC and AVIF ISO Base Media File Format metadata: item
  directory, associations, image properties, references, metadata extents,
  primary dimensions and image-sequence headers. Does not decode pixels or
  follow external data references.
  """
  alias FormatParser.Image
  alias FormatParser.Image.{HEIFBoxes, HEIFItems, HEIFTracks}

  @avif ~w(avif avis)
  @heic ~w(heic heix heim heis hevc hevx hevm hevs)
  @heif ~w(mif1 msf1 miaf)

  @doc "Extracts metadata from a recognized HEIF-family file."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(<<_::32, "ftyp", _::binary>> = file) do
    {boxes, warnings} = HEIFBoxes.parse(file)

    case file_type(List.first(boxes)) do
      {:ok, format, brands} ->
        image(file, boxes, format, brands, warnings)

      _ ->
        {:error, file}
    end
  end

  def parse(file), do: {:error, file}

  defp file_type(%{type: "ftyp", data: <<major::binary-size(4), minor::32, brands::binary>>})
       when byte_size(brands) <= 65_536 and rem(byte_size(brands), 4) == 0 do
    compatible = for <<brand::binary-size(4) <- brands>>, do: :binary.copy(brand)
    format = format(major, compatible)

    if format do
      {:ok, format,
       %{major_brand: :binary.copy(major), minor_version: minor, compatible_brands: compatible}}
    else
      :error
    end
  end

  defp file_type(_), do: :error

  defp format(major, _) when major in @avif, do: :avif
  defp format(major, _) when major in @heic, do: :heic

  defp format(major, compatible) do
    cond do
      Enum.any?(compatible, &(&1 in @avif)) -> :avif
      Enum.any?(compatible, &(&1 in @heic)) -> :heic
      major in @heif or Enum.any?(compatible, &(&1 in @heif)) -> :heif
      true -> nil
    end
  end

  defp image(file, boxes, format, brands, warnings) do
    meta = Enum.find(boxes, &(&1.type == "meta"))
    movie = Enum.find(boxes, &(&1.type == "moov"))
    {items, item_warnings} = HEIFItems.parse(meta, file)
    track_info = HEIFTracks.parse(movie)
    {width, height, source} = dimensions(items, track_info.tracks)
    groups = entity_groups(meta)

    metadata =
      brands
      |> Map.merge(items)
      |> Map.merge(track_info)
      |> Map.merge(%{
        boxes: HEIFBoxes.inventory(boxes),
        entity_groups: groups,
        dimension_source: source,
        warnings: warnings ++ item_warnings
      })

    %Image{format: format, width_px: width, height_px: height, intrinsics: metadata}
  end

  defp dimensions(%{primary_item: %{properties: props, metadata: metadata}}, tracks) do
    case Enum.find(props, &ispe?/1) do
      %{value: %{width_px: w, height_px: h}} -> {w, h, :primary_ispe}
      _ -> grid_dimensions(metadata, tracks)
    end
  end

  defp dimensions(_, tracks), do: track_dimensions(tracks)

  defp ispe?(%{type: "ispe", value: %{width_px: w, height_px: h}}), do: w > 0 and h > 0
  defp ispe?(_), do: false

  defp grid_dimensions(%{width_px: w, height_px: h}, _) when w > 0 and h > 0,
    do: {w, h, :primary_grid}

  defp grid_dimensions(_, tracks), do: track_dimensions(tracks)

  defp track_dimensions(tracks) do
    case Enum.find(tracks, &visual_track?/1) do
      %{header: %{width_px: w, height_px: h}} -> {w, h, :track_header}
      _ -> {nil, nil, nil}
    end
  end

  defp visual_track?(%{handler: type, header: %{width_px: w, height_px: h}})
       when type in ["pict", "vide"] and is_integer(w) and is_integer(h),
       do: w > 0 and h > 0

  defp visual_track?(_), do: false

  defp entity_groups(nil), do: []

  defp entity_groups(meta) do
    case HEIFBoxes.child(meta, "grpl") do
      nil -> []
      box -> box.children |> Enum.take(128) |> Enum.flat_map(&group/1)
    end
  end

  defp group(%{type: type, data: <<0, flags::24, id::32, count::32, data::binary>>})
       when count <= 4096 and count * 4 <= byte_size(data) do
    <<ids::binary-size(count * 4), rest::binary>> = data

    [
      %{
        type: type,
        group_id: id,
        flags: flags,
        entity_ids: for(<<n::32 <- ids>>, do: n),
        extra_bytes: byte_size(rest)
      }
    ]
  end

  defp group(_), do: []
end
