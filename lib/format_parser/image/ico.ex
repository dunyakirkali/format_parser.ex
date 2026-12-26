defmodule FormatParser.Image.ICO do
  @moduledoc """
  Reads standalone Windows icon and cursor directories and their embedded
  PNG or DIB metadata. Dimensions and legacy intrinsics describe the first
  directory entry; all entries are returned in directory order.
  """
  alias FormatParser.Image
  alias FormatParser.Image.IconDIB

  @max_entries 512
  @max_payload_bytes 16 * 1024 * 1024
  @max_pngs 8
  @png_signature <<0x89, "PNG", 13, 10, 26, 10>>

  @doc "Reads ICO or CUR metadata without rendering or decoding pixels."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(<<0::little-16, type::little-16, count::little-16, data::binary>> = file)
      when type in [1, 2] do
    format = if type == 1, do: :ico, else: :cur
    directory_length = count * 16
    available = min(div(byte_size(data), 16), count)
    read = min(available, @max_entries)
    <<directory::binary-size(read * 16), _::binary>> = data

    entries =
      directory
      |> directory_entries(format)
      |> Enum.with_index()
      |> Enum.map(fn {entry, index} -> Map.put(entry, :index, index) end)

    state = %{remaining: @max_payload_bytes, pngs: @max_pngs}
    minimum = 6 + directory_length

    {entries, _} =
      Enum.map_reduce(entries, state, fn entry, state ->
        read_entry(entry, file, minimum, state)
      end)

    warnings = directory_warnings(count, available) ++ overlap_warnings(entries)
    summarize(format, count, entries, warnings, byte_size(file))
  end

  def parse(file), do: {:error, file}

  defp directory_entries(data, format) do
    for <<width, height, colors, reserved, field1::little-16, field2::little-16, bytes::little-32,
          offset::little-32 <- data>> do
      base = %{
        width_byte: width,
        height_byte: height,
        width_px: dimension(width),
        height_px: dimension(height),
        num_color_palette: colors,
        reserved: reserved,
        data_offset: offset,
        data_length: bytes
      }

      fields =
        if format == :ico do
          %{color_planes: field1, bits_per_pixel: field2}
        else
          %{hotspot_horizontal_coords: field1, hotspot_vertical_coords: field2}
        end

      Map.merge(base, fields)
    end
  end

  defp dimension(0), do: 256
  defp dimension(n), do: n

  defp read_entry(entry, file, minimum, state) do
    warnings = entry_warnings(entry)
    valid = valid_range?(entry, minimum, byte_size(file))

    entry =
      Map.merge(entry, %{
        payload_valid: valid,
        warnings: warnings,
        encoding: :unknown,
        image_metadata: nil
      })

    cond do
      not valid ->
        {warn(entry, :invalid_payload_range), state}

      entry.data_length > state.remaining ->
        {warn(entry, :payload_budget_exhausted), state}

      true ->
        data = binary_part(file, entry.data_offset, entry.data_length)
        state = %{state | remaining: state.remaining - entry.data_length}
        decode_entry(entry, data, state)
    end
  end

  defp valid_range?(entry, minimum, total),
    do:
      entry.data_length > 0 and entry.data_offset >= minimum and
        entry.data_offset + entry.data_length <= total

  defp entry_warnings(entry) do
    conditions = [
      {entry.reserved != 0, :nonzero_entry_reserved},
      {Map.get(entry, :hotspot_horizontal_coords, 0) >= entry.width_px or
         Map.get(entry, :hotspot_vertical_coords, 0) >= entry.height_px, :hotspot_out_of_bounds}
    ]

    for {true, warning} <- conditions, do: warning
  end

  defp decode_entry(entry, <<@png_signature, _::binary>>, %{pngs: 0} = state),
    do: {entry |> Map.put(:encoding, :png) |> warn(:png_entry_limit), state}

  defp decode_entry(entry, <<@png_signature, _::binary>> = data, state) do
    entry = Map.put(entry, :encoding, :png)
    state = %{state | pngs: state.pngs - 1}

    case Image.PNG.parse(data) do
      %Image{} = png ->
        metadata = png_metadata(png)
        {with_metadata(entry, metadata), state}

      _ ->
        {warn(entry, :invalid_png), state}
    end
  end

  defp decode_entry(entry, data, state) do
    {metadata, warnings} = IconDIB.parse(data)

    entry =
      entry
      |> Map.put(
        :encoding,
        if(metadata[:header_type] in [nil, :unknown], do: :unknown, else: :dib)
      )
      |> Map.put(:warnings, entry.warnings ++ warnings)
      |> with_metadata(metadata)

    {entry, state}
  end

  defp png_metadata(png) do
    channels = Map.fetch!(%{0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4}, png.intrinsics.color_type)

    Map.merge(png.intrinsics, %{
      width_px: png.width_px,
      height_px: png.height_px,
      bits_per_pixel: channels * png.intrinsics.bit_depth,
      alpha_channel: png.intrinsics.color_type in [4, 6],
      transparency_metadata: Map.has_key?(png.intrinsics, :transparency)
    })
  end

  defp with_metadata(entry, metadata) do
    entry = entry |> Map.put(:image_metadata, metadata) |> validate_bit_depth(metadata)

    case metadata do
      %{width_px: w, height_px: h} when is_integer(w) and is_integer(h) ->
        if w == entry.width_px and h == entry.height_px,
          do: entry,
          else: warn(entry, :payload_dimension_mismatch)

      _ ->
        entry
    end
  end

  defp validate_bit_depth(%{bits_per_pixel: directory_bpp} = entry, %{bits_per_pixel: payload_bpp})
       when directory_bpp > 0 and payload_bpp != directory_bpp,
       do: warn(entry, :payload_bit_depth_mismatch)

  defp validate_bit_depth(entry, _), do: entry

  defp directory_warnings(count, available) do
    conditions = [
      {count == 0, :empty_directory},
      {available < count, :truncated_directory},
      {count > @max_entries, :directory_entry_limit}
    ]

    for {true, warning} <- conditions, do: warning
  end

  defp overlap_warnings(entries) do
    entries
    |> Enum.filter(& &1.payload_valid)
    |> Enum.sort_by(& &1.data_offset)
    |> Enum.reduce({0, []}, fn entry, {ending, warnings} ->
      warnings =
        if entry.data_offset < ending,
          do: [{:overlapping_payload, entry.index} | warnings],
          else: warnings

      {max(ending, entry.data_offset + entry.data_length), warnings}
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp summarize(format, count, entries, warnings, file_size) do
    first = List.first(entries) || %{}

    legacy =
      Map.take(first, [
        :num_color_palette,
        :color_planes,
        :bits_per_pixel,
        :hotspot_horizontal_coords,
        :hotspot_vertical_coords
      ])

    %Image{
      format: format,
      width_px: first[:width_px],
      height_px: first[:height_px],
      intrinsics:
        Map.merge(legacy, %{
          declared_image_count: count,
          image_count: length(entries),
          directory_type: if(format == :ico, do: 1, else: 2),
          file_size: file_size,
          entries: entries,
          warnings: warnings
        })
    }
  end

  defp warn(entry, warning), do: Map.update!(entry, :warnings, &(&1 ++ [warning]))
end
