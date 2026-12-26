defmodule FormatParser.Image.IconDIB do
  @moduledoc false

  import Bitwise
  alias FormatParser.Image.BMPHeader
  alias FormatParser.Metadata.ICC

  @max_header 65_536
  @max_palette 256
  @max_profile 1_048_576

  @doc "Reads a packed icon DIB and computes XOR and AND mask layout."
  @spec parse(binary()) :: {map(), [term()]}
  def parse(<<size::little-32, _::binary>> = data)
      when size >= 4 and size <= @max_header and size <= byte_size(data) do
    bytes = binary_part(data, 0, size)
    header = Map.put(BMPHeader.parse(bytes), :raw_header, :binary.copy(bytes))

    case header do
      %{header_type: :unknown} -> {header, [:unknown_dib_header]}
      _ -> decode(data, header)
    end
  end

  def parse(_), do: {%{}, [:invalid_dib_header]}

  defp decode(data, header) do
    {header, start, masks_warnings} = masks(data, header)
    {palette, pixels, palette_warnings} = palette(data, header, start)
    {layout, layout_warnings} = layout(header, pixels, byte_size(data))
    {profile, profile_warnings} = profile(data, header, layout, pixels)

    metadata =
      header
      |> Map.merge(palette)
      |> Map.merge(layout)
      |> Map.put(:color_profile, profile)

    {metadata, masks_warnings ++ palette_warnings ++ layout_warnings ++ profile_warnings}
  end

  defp masks(data, %{header_size: 40, compression: compression} = header)
       when compression in [:bitfields, :alpha_bitfields] do
    count = if compression == :alpha_bitfields, do: 4, else: 3
    ending = 40 + count * 4

    case slice(data, 40, count * 4) do
      {:ok, <<r::little-32, g::little-32, b::little-32, tail::binary>>} ->
        a = if tail == <<>>, do: nil, else: :binary.decode_unsigned(tail, :little)

        {Map.merge(header, %{
           color_masks: %{red: r, green: g, blue: b, alpha: a},
           mask_location: :after_header
         }), ending, []}

      :error ->
        {header, ending, [:truncated_color_masks]}
    end
  end

  defp masks(_, header), do: {header, header.header_size, []}

  defp palette(data, header, start) do
    count = color_count(header)
    width = header.palette_entry_bytes
    available = div(max(0, byte_size(data) - start), width)
    read_count = min(count, min(available, @max_palette))
    bytes = read_count * width

    colors =
      if bytes > 0 do
        {:ok, raw} = slice(data, start, bytes)
        palette_values(raw, width)
      else
        []
      end

    warnings =
      for {true, warning} <- [
            {count > available, :truncated_palette},
            {count > @max_palette, :palette_limit}
          ],
          do: warning

    {%{
       declared_palette_count: count,
       palette_offset: start,
       palette: colors,
       palette_count: length(colors)
     }, start + count * width, warnings}
  end

  defp color_count(%{colors_used: n}) when n > 0, do: n
  defp color_count(%{bits_per_pixel: bpp}) when bpp in 1..8, do: 1 <<< bpp
  defp color_count(_), do: 0

  defp palette_values(raw, 3) do
    for <<b, g, r <- raw>>, do: %{red: r, green: g, blue: b}
  end

  defp palette_values(raw, 4) do
    for <<b, g, r, reserved <- raw>>, do: %{red: r, green: g, blue: b, reserved: reserved}
  end

  defp layout(header, start, bound) do
    height = abs(header.signed_height)
    width = header.width
    valid = width > 0 and height > 0 and rem(height, 2) == 0
    actual_height = if valid, do: div(height, 2)

    base = %{
      width_px: if(width > 0, do: width),
      height_px: actual_height,
      row_order: if(header.signed_height < 0, do: :top_down, else: :bottom_up)
    }

    warnings =
      for {true, warning} <- [
            {not valid, :invalid_doubled_dib_dimensions},
            {header.signed_height < 0, :top_down_icon_dib},
            {header.planes != 1, :nonstandard_color_planes}
          ],
          do: warning

    {geometry, geometry_warnings} = bitmap_layout(header, base, start, bound)
    {Map.merge(base, geometry), warnings ++ geometry_warnings}
  end

  defp bitmap_layout(
         %{compression: compression, bits_per_pixel: bpp, planes: 1} = header,
         %{width_px: w, height_px: h},
         start,
         bound
       )
       when compression in [:rgb, :bitfields, :alpha_bitfields] and
              bpp in [1, 4, 8, 16, 24, 32] and is_integer(w) and is_integer(h) do
    xor_stride = stride(w, bpp)
    and_stride = stride(w, 1)
    xor_bytes = xor_stride * h
    and_bytes = and_stride * h
    and_offset = start + xor_bytes
    bound = pixel_bound(header, bound, start)
    xor_available = min(xor_bytes, max(0, bound - start))
    and_available = min(and_bytes, max(0, bound - and_offset))

    layout = %{
      xor_bitmap: %{
        offset: start,
        stride_bytes: xor_stride,
        expected_bytes: xor_bytes,
        available_bytes: xor_available
      },
      and_mask: %{
        offset: and_offset,
        stride_bytes: and_stride,
        expected_bytes: and_bytes,
        available_bytes: and_available,
        present: and_available == and_bytes
      },
      alpha_channel_possible: bpp == 32,
      trailing_bytes: max(0, bound - and_offset - and_bytes)
    }

    warnings =
      for {true, reason} <- [
            {xor_available < xor_bytes, :truncated_xor_bitmap},
            {and_available < and_bytes,
             if(and_available == 0, do: :missing_and_mask, else: :truncated_and_mask)}
          ],
          do: reason

    {layout, warnings}
  end

  defp bitmap_layout(_, _, _, _), do: {%{}, [:unknown_icon_bitmap_layout]}

  defp stride(width, bits), do: div(width * bits + 31, 32) * 4

  defp pixel_bound(
         %{color_space: space, profile_data_offset: offset, profile_data_size: size},
         bound,
         start
       )
       when space in [:profile_embedded, :profile_linked] and size > 0 and offset >= start,
       do: min(offset, bound)

  defp pixel_bound(_, bound, _), do: bound

  defp profile(
         data,
         %{color_space: space, profile_data_offset: offset, profile_data_size: size},
         layout,
         start
       )
       when space in [:profile_embedded, :profile_linked] do
    ending =
      case layout do
        %{alpha_channel_possible: true, and_mask: %{offset: mask_offset, available_bytes: 0}} ->
          mask_offset

        %{and_mask: %{offset: mask_offset, expected_bytes: bytes}} ->
          mask_offset + bytes

        _ ->
          byte_size(data)
      end

    if offset >= max(ending, start) and size > 0 and size <= @max_profile do
      case slice(data, offset, size) do
        {:ok, bytes} -> decode_profile(space, offset, :binary.copy(bytes))
        :error -> {nil, [:invalid_profile_range]}
      end
    else
      {nil, [:invalid_or_excessive_profile_range]}
    end
  end

  defp profile(_, _, _, _), do: {nil, []}

  defp decode_profile(:profile_embedded, offset, bytes) do
    result = ICC.parse(bytes)
    warnings = if match?({:error, _}, result), do: [:invalid_icc_profile], else: []
    {%{type: :embedded, offset: offset, data: bytes, decoded: result}, warnings}
  end

  defp decode_profile(:profile_linked, offset, bytes) do
    {filename, warnings} =
      case :binary.split(bytes, <<0>>) do
        [name, _] -> {name, []}
        [name] -> {name, [:unterminated_profile_filename]}
      end

    {%{type: :linked, offset: offset, filename: filename, data: bytes}, warnings}
  end

  defp slice(data, start, size) when start >= 0 and size >= 0 and start + size <= byte_size(data),
    do: {:ok, binary_part(data, start, size)}

  defp slice(_, _, _), do: :error
end
