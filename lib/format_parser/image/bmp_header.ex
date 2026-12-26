defmodule FormatParser.Image.BMPHeader do
  @moduledoc """
  Decodes Windows and OS/2 DIB headers used by BMP files, including color
  masks, calibrated color space and V5 profile references.
  """
  import Bitwise

  @windows_types %{
    40 => :bitmap_info,
    52 => :bitmap_v2,
    56 => :bitmap_v3,
    108 => :bitmap_v4,
    124 => :bitmap_v5
  }
  @os2_sizes [16, 20, 24, 28, 32, 36, 44, 48, 60, 64]
  @windows_compression %{
    0 => :rgb,
    1 => :rle8,
    2 => :rle4,
    3 => :bitfields,
    4 => :jpeg,
    5 => :png,
    6 => :alpha_bitfields,
    11 => :cmyk,
    12 => :cmyk_rle8,
    13 => :cmyk_rle4
  }
  @os2_compression %{0 => :rgb, 1 => :rle8, 2 => :rle4, 3 => :huffman_1d, 4 => :rle24}
  @spaces %{
    0 => :calibrated_rgb,
    0x73524742 => :srgb,
    0x57696E20 => :windows,
    0x4C494E4B => :profile_linked,
    0x4D424544 => :profile_embedded
  }
  @intents %{
    1 => :saturation,
    2 => :relative_colorimetric,
    4 => :perceptual,
    8 => :absolute_colorimetric
  }

  @doc "Decodes a complete DIB header; unknown types retain their declared size."
  @spec parse(binary()) :: map()
  def parse(<<12::little-32, w::little-16, h::little-16, planes::little-16, bpp::little-16>>) do
    %{
      header_type: :bitmap_core,
      header_size: 12,
      width: w,
      signed_height: h,
      planes: planes,
      bits_per_pixel: bpp,
      palette_entry_bytes: 3,
      compression_code: 0,
      compression: :rgb,
      colors_used: 0
    }
  end

  def parse(<<size::little-32, _::binary>> = data)
      when size in @os2_sizes and byte_size(data) == size do
    # OS/2 allows short headers with omitted trailing fields defaulted to zero.
    padded = data <> :binary.copy(<<0>>, 64 - size)
    os2_header(padded, size)
  end

  def parse(
        <<size::little-32, w::little-signed-32, h::little-signed-32, planes::little-16,
          bpp::little-16, compression::little-32, image_size::little-32, xppm::little-signed-32,
          yppm::little-signed-32, colors::little-32, important::little-32, rest::binary>>
      )
      when is_map_key(@windows_types, size) do
    base = %{
      header_type: Map.fetch!(@windows_types, size),
      header_size: size,
      width: w,
      signed_height: h,
      planes: planes,
      bits_per_pixel: bpp,
      palette_entry_bytes: 4,
      compression_code: compression,
      compression: Map.get(@windows_compression, compression, :unknown),
      image_size: image_size,
      x_pixels_per_meter: xppm,
      y_pixels_per_meter: yppm,
      colors_used: colors,
      important_colors: important
    }

    Map.merge(base, extended(size, rest))
  end

  def parse(<<size::little-32, _::binary>>), do: %{header_type: :unknown, header_size: size}
  def parse(_), do: %{header_type: :unknown, header_size: nil}

  defp os2_header(
         <<_::32, w::little-32, h::little-32, planes::little-16, bpp::little-16,
           compression::little-32, image_size::little-32, xppm::little-32, yppm::little-32,
           colors::little-32, important::little-32, units::little-16, reserved::little-16,
           recording::little-16, rendering::little-16, size1::little-32, size2::little-32,
           encoding::little-32, identifier::little-32>>,
         size
       ) do
    %{
      header_type: :os2_bitmap_v2,
      header_size: size,
      width: w,
      signed_height: h,
      planes: planes,
      bits_per_pixel: bpp,
      palette_entry_bytes: 4,
      compression_code: compression,
      compression: Map.get(@os2_compression, compression, :unknown),
      image_size: image_size,
      x_pixels_per_meter: xppm,
      y_pixels_per_meter: yppm,
      colors_used: colors,
      important_colors: important,
      os2: %{
        units: units,
        reserved: reserved,
        recording: recording,
        rendering: rendering,
        halftone_size_1: size1,
        halftone_size_2: size2,
        color_encoding: encoding,
        identifier: identifier
      }
    }
  end

  defp extended(40, _), do: %{}

  defp extended(52, <<r::little-32, g::little-32, b::little-32>>),
    do: %{color_masks: masks(r, g, b, nil), mask_location: :header}

  defp extended(56, <<r::little-32, g::little-32, b::little-32, a::little-32>>),
    do: %{color_masks: masks(r, g, b, a), mask_location: :header}

  defp extended(
         size,
         <<r::little-32, g::little-32, b::little-32, a::little-32, space::little-32,
           endpoints::binary-size(36), gamma_r::little-32, gamma_g::little-32, gamma_b::little-32,
           rest::binary>>
       )
       when size in [108, 124] do
    %{
      color_masks: masks(r, g, b, a),
      mask_location: :header,
      color_space_code: space,
      color_space: Map.get(@spaces, space, :unknown),
      cie_xyz_endpoints: xyz(endpoints),
      gamma: %{red: {gamma_r, 65_536}, green: {gamma_g, 65_536}, blue: {gamma_b, 65_536}}
    }
    |> Map.merge(v5(rest))
  end

  defp extended(_, _), do: %{}

  defp v5(<<intent::little-32, offset::little-32, length::little-32, reserved::little-32>>),
    do: %{
      rendering_intent_code: intent,
      rendering_intent: Map.get(@intents, intent, :unknown),
      profile_data_offset: offset,
      profile_data_size: length,
      v5_reserved: reserved
    }

  defp v5(_), do: %{}

  defp xyz(<<r::binary-size(12), g::binary-size(12), b::binary-size(12)>>),
    do: %{red: coordinate(r), green: coordinate(g), blue: coordinate(b)}

  defp coordinate(<<x::little-signed-32, y::little-signed-32, z::little-signed-32>>),
    do: %{x: {x, 1 <<< 30}, y: {y, 1 <<< 30}, z: {z, 1 <<< 30}}

  defp masks(r, g, b, a), do: %{red: r, green: g, blue: b, alpha: a}
end
