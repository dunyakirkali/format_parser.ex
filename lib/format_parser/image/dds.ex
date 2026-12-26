defmodule FormatParser.Image.DDS do
  @moduledoc """
  Reads Microsoft DirectDraw Surface headers, legacy pixel formats and the
  optional DX10 extension. Describes textures, arrays, cubemaps, volume
  textures and mip layouts without decompressing or copying texture pixels.
  """
  import Bitwise
  alias FormatParser.Image
  alias FormatParser.Image.DDSFormat

  @header_flags %{
    0x1 => :caps,
    0x2 => :height,
    0x4 => :width,
    0x8 => :pitch,
    0x1000 => :pixel_format,
    0x20000 => :mipmap_count,
    0x80000 => :linear_size,
    0x800000 => :depth
  }
  @pf_flags %{
    0x1 => :alpha_pixels,
    0x2 => :alpha,
    0x4 => :fourcc,
    0x8 => :palette_indexed_4,
    0x10 => :palette_indexed_to_8,
    0x20 => :palette_indexed_8,
    0x40 => :rgb,
    0x80 => :compressed,
    0x100 => :rgb_to_yuv,
    0x200 => :yuv,
    0x400 => :z_buffer,
    0x800 => :palette_indexed_1,
    0x1000 => :palette_indexed_2,
    0x2000 => :z_pixels,
    0x4000 => :stencil_buffer,
    0x8000 => :alpha_premultiplied,
    0x20000 => :luminance,
    0x40000 => :bump_luminance,
    0x80000 => :bump_dudv
  }
  @caps_flags %{0x8 => :complex, 0x1000 => :texture, 0x400000 => :mipmap}
  @faces [
    {0x400, :positive_x},
    {0x800, :negative_x},
    {0x1000, :positive_y},
    {0x2000, :negative_y},
    {0x4000, :positive_z},
    {0x8000, :negative_z}
  ]
  @caps2_flags Map.merge(Map.new(@faces), %{0x200 => :cubemap, 0x200000 => :volume})
  @dimensions %{0 => :unknown, 1 => :buffer, 2 => :texture_1d, 3 => :texture_2d, 4 => :texture_3d}
  @alpha_modes %{0 => :unknown, 1 => :straight, 2 => :premultiplied, 3 => :opaque, 4 => :custom}

  @doc "Recognizes a valid-sized DDS header and extracts bounded texture metadata."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(
        <<"DDS ", 124::little-32, flags::little-32, h::little-32, w::little-32, pitch::little-32,
          depth::little-32, mips::little-32, reserved::binary-size(44), 32::little-32,
          pf_flags::little-32, fourcc::binary-size(4), bits::little-32, r::little-32,
          g::little-32, b::little-32, a::little-32, caps::little-32, caps2::little-32,
          caps3::little-32, caps4::little-32, reserved2::little-32, payload::binary>> = file
      ) do
    pf = %{
      size: 32,
      flags: pf_flags,
      flag_names: flag_names(pf_flags, @pf_flags),
      fourcc: :binary.copy(fourcc),
      fourcc_code: :binary.decode_unsigned(fourcc, :little),
      bits_per_pixel: bits,
      masks: %{red: r, green: g, blue: b, alpha: a}
    }

    header = %{
      header_size: 124,
      flags: flags,
      flag_names: flag_names(flags, @header_flags),
      width: w,
      height: h,
      pitch_or_linear_size: pitch,
      declared_depth: depth,
      declared_mipmap_count: mips,
      reserved1: for(<<v::little-32 <- reserved>>, do: v),
      pixel_format: pf,
      caps: caps,
      caps_names: flag_names(caps, @caps_flags),
      caps2: caps2,
      caps2_names: flag_names(caps2, @caps2_flags),
      caps3: caps3,
      caps4: caps4,
      reserved2: reserved2
    }

    case dx10(pf, payload) do
      {:ok, extension, offset, data} -> image(header, extension, offset, data)
      :error -> {:error, file}
    end
  end

  def parse(file), do: {:error, file}

  defp dx10(%{flags: flags, fourcc: "DX10"}, data) when (flags &&& 4) != 0 do
    case data do
      <<format::little-32, dimension::little-32, misc::little-32, array_size::little-32,
        misc2::little-32, rest::binary>> ->
        alpha = misc2 &&& 7

        extension = %{
          dxgi_format: format,
          resource_dimension_code: dimension,
          resource_dimension: Map.get(@dimensions, dimension, :unknown),
          misc_flags: misc,
          array_size: array_size,
          misc_flags2: misc2,
          alpha_mode_code: alpha,
          alpha_mode: Map.get(@alpha_modes, alpha, :reserved)
        }

        {:ok, extension, 148, rest}

      _ ->
        :error
    end
  end

  defp dx10(_, data), do: {:ok, nil, 128, data}

  defp image(header, extension, offset, data) do
    format = DDSFormat.parse(header.pixel_format, extension)
    format = Map.merge(format, format_details(format.layout))
    texture = texture(header, extension)
    {palette, data_offset, payload_bytes, palette_warnings} = palette(format, offset, data)
    layout = mip_layout(header, texture, format)

    warnings =
      validate(header, extension, texture, format, layout, payload_bytes) ++ palette_warnings

    intrinsics =
      header
      |> Map.merge(texture)
      |> Map.merge(layout)
      |> Map.merge(%{
        dx10: extension,
        texture_format: format,
        header_bytes: offset,
        data_offset: data_offset,
        payload_bytes: payload_bytes,
        palette: palette,
        declared_pitch_bytes:
          if(set?(header.flags, 0x8), do: header.pitch_or_linear_size, else: nil),
        declared_linear_size:
          if(set?(header.flags, 0x80000), do: header.pitch_or_linear_size, else: nil),
        warnings: warnings
      })

    %Image{
      format: :dds,
      width_px: positive(header.width),
      height_px: positive(header.height),
      intrinsics: intrinsics
    }
  end

  defp format_details({:block, bytes}),
    do: %{
      block_width: 4,
      block_height: 4,
      bytes_per_block: bytes,
      nominal_bits_per_pixel: div(bytes * 8, 16)
    }

  defp format_details({:linear, bits}), do: %{nominal_bits_per_pixel: bits}

  defp format_details({:packed, pixels, bytes}),
    do: %{
      pixels_per_unit: pixels,
      bytes_per_unit: bytes,
      nominal_bits_per_pixel: div(bytes * 8, pixels)
    }

  defp format_details({:planar_420, bytes}), do: %{nominal_bits_per_pixel: bytes * 6}
  defp format_details(:nv11), do: %{nominal_bits_per_pixel: 12}
  defp format_details(:p208), do: %{nominal_bits_per_pixel: 16}
  defp format_details(_), do: %{nominal_bits_per_pixel: nil}

  defp texture(header, nil) do
    cube = set?(header.caps2, 0x200)
    volume = set?(header.caps2, 0x200000) or set?(header.flags, 0x800000)
    faces = if cube, do: flag_names(header.caps2, Map.new(@faces)), else: []
    dimension = if volume, do: :texture_3d, else: :texture_2d

    alpha =
      if (set?(header.pixel_format.flags, 0x4) and header.pixel_format.fourcc in ["DXT2", "DXT4"]) or
           set?(header.pixel_format.flags, 0x8000),
         do: :premultiplied,
         else: :unknown

    texture_map(header, dimension, 1, cube, faces, alpha)
  end

  defp texture(header, extension) do
    cube = set?(extension.misc_flags, 0x4)
    faces = if cube, do: Enum.map(@faces, &elem(&1, 1)), else: []

    texture_map(
      header,
      extension.resource_dimension,
      extension.array_size,
      cube,
      faces,
      extension.alpha_mode
    )
  end

  defp texture_map(header, dimension, array_size, cube, faces, alpha) do
    depth = if dimension == :texture_3d, do: header.declared_depth, else: 1
    face_count = if cube, do: length(faces), else: 1

    %{
      resource_dimension: dimension,
      array_size: array_size,
      cubemap: cube,
      cubemap_faces: faces,
      face_count: face_count,
      depth: depth,
      mipmap_count: max(1, header.declared_mipmap_count),
      alpha_mode: alpha,
      array_surfaces: array_size * face_count
    }
  end

  defp palette(%{source: :legacy_palette}, offset, data) do
    case data do
      <<bytes::binary-size(1024), rest::binary>> ->
        palette = %{
          entry_count: 256,
          data: :binary.copy(bytes),
          entries: for(<<v::little-32 <- bytes>>, do: v)
        }

        {palette, offset + 1024, byte_size(rest), []}

      _ ->
        {nil, nil, 0, [:truncated_palette]}
    end
  end

  defp palette(_, offset, data), do: {nil, offset, byte_size(data), []}

  defp mip_layout(header, texture, format) do
    if valid_geometry?(header, texture) do
      levels =
        Enum.map(0..(texture.mipmap_count - 1), &mip_level(header, texture, format.layout, &1))

      expected =
        if format.layout,
          do: Enum.sum(Enum.map(levels, & &1.volume_bytes)) * texture.array_surfaces,
          else: nil

      %{
        mip_levels: levels,
        expected_tight_payload_bytes: expected,
        subresource_count: texture.mipmap_count * texture.array_surfaces
      }
    else
      %{mip_levels: [], expected_tight_payload_bytes: nil, subresource_count: nil}
    end
  end

  defp valid_geometry?(header, texture) do
    header.width > 0 and header.height > 0 and texture.depth > 0 and texture.array_surfaces > 0 and
      texture.mipmap_count <= max_mips(max(header.width, max(header.height, texture.depth))) and
      dimension_valid?(header, texture)
  end

  defp dimension_valid?(header, %{resource_dimension: :texture_1d, cubemap: false}),
    do: header.height == 1

  defp dimension_valid?(header, %{resource_dimension: :texture_2d, cubemap: true}),
    do: header.width == header.height

  defp dimension_valid?(_, %{resource_dimension: :texture_2d}), do: true

  defp dimension_valid?(_, %{resource_dimension: :texture_3d, cubemap: false, array_size: 1}),
    do: true

  defp dimension_valid?(_, _), do: false

  defp max_mips(n), do: count_bits(n, 0)
  defp count_bits(0, count), do: count
  defp count_bits(n, count), do: count_bits(n >>> 1, count + 1)

  defp mip_level(header, texture, layout, level) do
    width = max(1, header.width >>> level)
    height = max(1, header.height >>> level)
    depth = max(1, texture.depth >>> level)
    {row, slice} = DDSFormat.pitches(layout, width, height) || {nil, nil}

    %{
      level: level,
      width: width,
      height: height,
      depth: depth,
      row_pitch_bytes: row,
      slice_pitch_bytes: slice,
      volume_bytes: if(is_integer(slice), do: slice * depth, else: nil)
    }
  end

  defp validate(header, extension, texture, format, layout, payload_bytes) do
    max_count = max_mips(max(header.width, max(header.height, texture.depth)))

    conditions = [
      {header.width == 0 or header.height == 0, :invalid_texture_dimensions},
      {texture.depth == 0, :invalid_volume_depth},
      {texture.array_size == 0, :invalid_array_size},
      {texture.cubemap and texture.face_count == 0, :missing_cubemap_faces},
      {not dimension_valid?(header, texture), :invalid_resource_geometry},
      {texture.mipmap_count > max_count, :invalid_mipmap_count},
      {format.name == nil or Map.get(format, :dxgi_format) in [0, 0xFFFFFFFF],
       :unknown_texture_format},
      {format.name != nil and format.layout == nil, :storage_layout_not_available},
      {Map.get(format, :ambiguous_numeric_fourcc, false), :ambiguous_numeric_fourcc},
      {set?(header.flags, 0x8) and set?(header.flags, 0x80000), :conflicting_pitch_flags},
      {is_integer(layout.expected_tight_payload_bytes) and
         payload_bytes < layout.expected_tight_payload_bytes, :payload_shorter_than_tight_layout}
    ]

    for({true, warning} <- conditions, do: warning) ++ extension_warnings(extension)
  end

  defp extension_warnings(nil), do: []

  defp extension_warnings(extension) do
    conditions = [
      {extension.alpha_mode == :reserved, :reserved_alpha_mode},
      {(extension.misc_flags2 &&& 0xFFFFFFF8) != 0, :reserved_misc_flags2}
    ]

    for {true, warning} <- conditions, do: warning
  end

  defp positive(n) when n > 0, do: n
  defp positive(_), do: nil
  defp set?(value, bit), do: (value &&& bit) != 0

  defp flag_names(value, names),
    do: for({bit, name} <- Enum.sort(names), set?(value, bit), do: name)
end
