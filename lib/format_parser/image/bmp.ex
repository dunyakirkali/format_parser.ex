defmodule FormatParser.Image.BMP do
  @moduledoc """
  Parses single-image BM bitmap files, including DIB header variants, palettes,
  color masks, pixel layout and embedded/linked profile metadata. Pixel data
  remains compressed or opaque; linked profiles are never opened.
  """
  import Bitwise
  alias FormatParser.Image
  alias FormatParser.Image.BMPHeader
  alias FormatParser.Metadata.ICC

  @max_header 65_536
  @max_palette 4096
  @max_profile 16 * 1024 * 1024
  @max_embedded 16 * 1024 * 1024

  @doc "Parses a BMP binary with bounded metadata and diagnostic warnings."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(
        <<"BM", size::little-32, reserved1::little-16, reserved2::little-16, offset::little-32,
          dib_size::little-32, _::binary>> = file
      ) do
    file_header = %{
      declared_file_size: size,
      reserved1: reserved1,
      reserved2: reserved2,
      pixel_data_offset: offset,
      actual_file_size: byte_size(file),
      dib_header_size: dib_size
    }

    {bound, warnings} = file_bound(file_header)
    file_header = Map.put(file_header, :trailing_bytes, byte_size(file) - bound)
    context = %{file: file, file_header: file_header, bound: bound, warnings: warnings}

    case read_dib(file, dib_size, bound) do
      {:ok, header} ->
        parse_header(context, header)

      {:error, reason} ->
        %Image{
          format: :bmp,
          intrinsics: Map.merge(file_header, %{warnings: warnings ++ [reason]})
        }
    end
  end

  def parse(file), do: {:error, file}

  defp file_bound(%{
         declared_file_size: size,
         actual_file_size: actual,
         pixel_data_offset: offset
       }) do
    cond do
      size == 0 or size < offset or size < 18 -> {actual, [:invalid_declared_file_size]}
      size > actual -> {actual, [:truncated_file]}
      size < actual -> {size, [:trailing_file_data]}
      true -> {actual, []}
    end
  end

  defp read_dib(_, size, _) when size < 4, do: {:error, :invalid_dib_size}
  defp read_dib(_, size, _) when size > @max_header, do: {:error, :dib_size_limit_reached}

  defp read_dib(file, size, bound) do
    case slice(file, 14, size, bound) do
      {:ok, bytes} -> {:ok, Map.put(BMPHeader.parse(bytes), :raw_header, :binary.copy(bytes))}
      :error -> {:error, :truncated_dib_header}
    end
  end

  defp parse_header(context, %{header_type: :unknown} = header) do
    meta =
      context.file_header
      |> Map.merge(header)
      |> Map.put(:warnings, context.warnings ++ [:unknown_dib_header])

    %Image{format: :bmp, intrinsics: meta}
  end

  defp parse_header(context, header) do
    {header, mask_end, warnings} = external_masks(context, header)
    {palette, palette_end, palette_warnings} = palette(context, header, mask_end)
    {pixels, pixel_warnings} = pixel_layout(context, header, palette_end)
    {profile, profile_warnings} = profile(context, header, palette_end, pixels)
    {embedded, embedded_warnings} = embedded_image(context, header, pixels)
    embedded_warnings = embedded_warnings ++ embedded_dimensions(embedded, header)

    warnings =
      context.warnings ++
        warnings ++
        palette_warnings ++
        pixel_warnings ++ profile_warnings ++ embedded_warnings ++ validate_header(header)

    meta =
      context.file_header
      |> Map.merge(header)
      |> Map.merge(palette)
      |> Map.merge(pixels)
      |> Map.put(:default_color_masks, default_masks(header))
      |> Map.merge(%{
        color_profile: profile,
        embedded_image: embedded,
        row_order: if(header.signed_height < 0, do: :top_down, else: :bottom_up),
        warnings: warnings
      })

    %Image{
      format: :bmp,
      width_px: positive(header.width),
      height_px: positive(abs(header.signed_height)),
      intrinsics: meta
    }
  end

  defp positive(n) when n > 0, do: n
  defp positive(_), do: nil

  defp external_masks(context, %{header_size: 40, compression: compression} = header)
       when compression in [:bitfields, :alpha_bitfields] do
    count = if compression == :alpha_bitfields, do: 4, else: 3
    ending = 54 + count * 4
    bound = min(context.bound, context.file_header.pixel_data_offset)

    case slice(context.file, 54, count * 4, bound) do
      {:ok, <<r::little-32, g::little-32, b::little-32, tail::binary>>} ->
        alpha = if tail == <<>>, do: nil, else: :binary.decode_unsigned(tail, :little)

        fields = %{
          color_masks: %{red: r, green: g, blue: b, alpha: alpha},
          mask_location: :after_header
        }

        {Map.merge(header, fields), ending, []}

      :error ->
        {header, ending, [:truncated_color_masks]}
    end
  end

  defp external_masks(_, header), do: {header, 14 + header.header_size, []}

  defp declared_colors(%{colors_used: count}) when count > 0, do: count
  defp declared_colors(%{compression: compression}) when compression in [:jpeg, :png], do: 0
  defp declared_colors(%{bits_per_pixel: bpp}) when bpp in 1..8, do: 1 <<< bpp
  defp declared_colors(_), do: 0

  defp palette(context, header, start) do
    count = declared_colors(header)
    width = header.palette_entry_bytes
    bound = min(context.bound, context.file_header.pixel_data_offset)
    bound = min(bound, profile_before_pixels(header, bound, start))
    available = div(max(0, bound - start), width)
    read_count = min(count, min(available, @max_palette))
    colors = read_colors(context.file, start, read_count, width)
    warnings = if count > available, do: [:truncated_palette], else: []
    warnings = if count > @max_palette, do: warnings ++ [:palette_limit_reached], else: warnings

    {%{
       palette: colors,
       palette_offset: start,
       declared_palette_count: count,
       palette_count: length(colors),
       palette_bytes: read_count * width
     }, start + count * width, warnings}
  end

  defp read_colors(_, _, 0, _), do: []

  defp read_colors(file, offset, count, 3) do
    for <<b, g, r <- binary_part(file, offset, count * 3)>>, do: %{red: r, green: g, blue: b}
  end

  defp read_colors(file, offset, count, 4) do
    for <<b, g, r, reserved <- binary_part(file, offset, count * 4)>>,
      do: %{red: r, green: g, blue: b, reserved: reserved}
  end

  defp profile_range(
         %{color_space: space, profile_data_offset: offset, profile_data_size: size} = header
       )
       when space in [:profile_linked, :profile_embedded] and size > 0 and
              offset >= header.header_size,
       do: {14 + offset, size}

  defp profile_range(_), do: nil

  defp profile_before_pixels(header, bound, start) do
    case profile_range(header) do
      {offset, _} when offset >= start and offset < bound -> offset
      _ -> bound
    end
  end

  defp pixel_layout(context, header, palette_end) do
    offset = context.file_header.pixel_data_offset
    valid = offset >= palette_end and offset <= context.bound
    {stride, expected} = stride(header)
    declared = Map.get(header, :image_size, 0)
    size = if declared > 0, do: declared, else: expected

    end_bound =
      case profile_range(header) do
        {profile_offset, _} when profile_offset >= offset -> min(profile_offset, context.bound)
        _ -> context.bound
      end

    available = if valid, do: max(0, end_bound - offset), else: 0
    warnings = pixel_warnings(valid, size, available, expected, declared)

    {%{
       pixel_offset_valid: valid,
       row_stride_bytes: stride,
       calculated_image_bytes: expected,
       pixel_data_size: size,
       pixel_bytes_available: available
     }, warnings}
  end

  defp pixel_warnings(valid, size, available, expected, declared) do
    conditions = [
      {not valid, :invalid_pixel_data_offset},
      {valid and is_integer(size) and size > available, :truncated_pixel_data},
      {is_integer(expected) and declared > 0 and declared < expected,
       :image_size_smaller_than_stride}
    ]

    for {true, warning} <- conditions, do: warning
  end

  defp stride(%{
         compression: compression,
         width: w,
         signed_height: h,
         planes: 1,
         bits_per_pixel: bpp
       })
       when compression in [:rgb, :bitfields, :alpha_bitfields, :cmyk] and w > 0 and h != 0 and
              bpp in 1..64 do
    stride = div(w * bpp + 31, 32) * 4
    {stride, stride * abs(h)}
  end

  defp stride(_), do: {nil, nil}

  defp profile(context, %{color_space: space} = header, palette_end, pixels)
       when space in [:profile_linked, :profile_embedded] do
    case profile_range(header) do
      {offset, size} -> read_profile(context, space, offset, size, palette_end, pixels)
      nil -> {nil, [:invalid_profile_reference]}
    end
  end

  defp profile(_, _, _, _), do: {nil, []}

  defp read_profile(_, _, _, size, _, _) when size > @max_profile,
    do: {nil, [:profile_limit_reached]}

  defp read_profile(context, space, offset, size, palette_end, pixels) do
    pixel_start = context.file_header.pixel_data_offset
    pixel_size = max(pixels.pixel_data_size || 0, pixels.calculated_image_bytes || 0)

    overlap =
      offset == pixel_start or (offset < pixel_start + pixel_size and offset + size > pixel_start)

    if offset >= palette_end and not overlap do
      case slice(context.file, offset, size, context.bound) do
        {:ok, data} -> decode_profile(space, offset, :binary.copy(data))
        :error -> {nil, [:invalid_profile_reference]}
      end
    else
      {nil, [:overlapping_profile_reference]}
    end
  end

  defp decode_profile(:profile_embedded, offset, data) do
    result = ICC.parse(data)
    warnings = if match?({:error, _}, result), do: [:invalid_icc_profile], else: []

    {%{type: :embedded, offset: offset, length: byte_size(data), data: data, decoded: result},
     warnings}
  end

  defp decode_profile(:profile_linked, offset, data) do
    # The filename is metadata, not permission to access the filesystem or network.
    {path, warnings} =
      case :binary.split(data, <<0>>) do
        [name, _] -> {name, []}
        [name] -> {name, [:unterminated_profile_filename]}
      end

    {%{
       type: :linked,
       offset: offset,
       length: byte_size(data),
       data: data,
       filename: :binary.copy(path)
     }, warnings}
  end

  defp embedded_image(context, %{compression: type}, %{pixel_offset_valid: true} = pixels)
       when type in [:jpeg, :png] do
    size = pixels.pixel_data_size || pixels.pixel_bytes_available
    offset = context.file_header.pixel_data_offset

    cond do
      size > @max_embedded -> {nil, [:embedded_image_limit_reached]}
      size <= 0 or size > pixels.pixel_bytes_available -> {nil, [:invalid_embedded_image_range]}
      true -> decode_embedded(type, binary_part(context.file, offset, size))
    end
  end

  defp embedded_image(_, _, _), do: {nil, []}

  defp decode_embedded(:jpeg, <<0xFF, 0xD8, 0xFF, _::binary>> = data),
    do: embedded_result(Image.JPEG.parse(data))

  defp decode_embedded(:png, <<0x89, "PNG", 13, 10, 26, 10, _::binary>> = data),
    do: embedded_result(Image.PNG.parse(data))

  defp decode_embedded(_, _), do: {nil, [:invalid_embedded_image_signature]}

  defp embedded_result(%Image{} = image), do: {image, []}
  defp embedded_result(_), do: {nil, [:invalid_embedded_image]}

  defp embedded_dimensions(%Image{width_px: w, height_px: h}, header)
       when is_integer(w) and is_integer(h) do
    if w == header.width and h == abs(header.signed_height),
      do: [],
      else: [:embedded_dimension_mismatch]
  end

  defp embedded_dimensions(_, _), do: []

  defp default_masks(%{compression: :rgb, bits_per_pixel: 16, header_type: type})
       when type in [:bitmap_info, :bitmap_v2, :bitmap_v3, :bitmap_v4, :bitmap_v5],
       do: %{red: 0x7C00, green: 0x03E0, blue: 0x001F, alpha: nil}

  defp default_masks(%{compression: :rgb, bits_per_pixel: bpp, header_type: type})
       when bpp in [24, 32] and
              type in [:bitmap_info, :bitmap_v2, :bitmap_v3, :bitmap_v4, :bitmap_v5],
       do: %{red: 0xFF0000, green: 0x00FF00, blue: 0x0000FF, alpha: nil}

  defp default_masks(_), do: nil

  defp validate_header(header) do
    conditions = [
      {header.width <= 0 or header.signed_height == 0, :invalid_dimensions},
      {header.planes != 1, :nonstandard_color_planes},
      {header.compression == :unknown, :unknown_compression},
      {header.signed_height < 0 and
         header.compression not in [:rgb, :bitfields, :alpha_bitfields],
       :compressed_top_down_bitmap},
      {Map.get(header, :v5_reserved, 0) != 0, :nonzero_v5_reserved}
    ]

    for({true, warning} <- conditions, do: warning) ++ mask_warnings(header)
  end

  defp mask_warnings(%{
         compression: compression,
         bits_per_pixel: bpp,
         color_masks: %{red: r, green: g, blue: b, alpha: alpha}
       })
       when compression in [:bitfields, :alpha_bitfields] do
    masks = [r, g, b, alpha || 0]
    required = if compression == :alpha_bitfields, do: masks, else: [r, g, b]

    conditions = [
      {Enum.any?(required, &(&1 == 0)), :empty_color_mask},
      {Enum.sum(masks) != Enum.reduce(masks, 0, &bor/2), :overlapping_color_masks},
      {bpp <= 32 and Enum.any?(masks, &(&1 >= 1 <<< bpp)), :color_mask_outside_bit_depth},
      {Enum.any?(masks, &noncontiguous?/1), :noncontiguous_color_mask}
    ]

    for {true, warning} <- conditions, do: warning
  end

  defp mask_warnings(_), do: []
  defp noncontiguous?(0), do: false
  defp noncontiguous?(mask), do: (mask &&& mask + (mask &&& -mask)) != 0

  defp slice(file, offset, size, bound)
       when offset >= 0 and size >= 0 and offset + size <= bound and
              offset + size <= byte_size(file),
       do: {:ok, binary_part(file, offset, size)}

  defp slice(_, _, _, _), do: :error
end
