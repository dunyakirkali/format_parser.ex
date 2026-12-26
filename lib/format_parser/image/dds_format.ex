defmodule FormatParser.Image.DDSFormat do
  @moduledoc """
  Interprets legacy DDS pixel format fields and the DXGI format enumeration.
  Layout descriptors permit calculation of nominal tightly packed surface sizes;
  unknown or opaque storage layouts are left uncalculated.
  """
  import Bitwise

  # Numeric DXGI enum values as published in Microsoft's dxgiformat.h.
  @dxgi_names %{
    0 => "UNKNOWN",
    1 => "R32G32B32A32_TYPELESS",
    2 => "R32G32B32A32_FLOAT",
    3 => "R32G32B32A32_UINT",
    4 => "R32G32B32A32_SINT",
    5 => "R32G32B32_TYPELESS",
    6 => "R32G32B32_FLOAT",
    7 => "R32G32B32_UINT",
    8 => "R32G32B32_SINT",
    9 => "R16G16B16A16_TYPELESS",
    10 => "R16G16B16A16_FLOAT",
    11 => "R16G16B16A16_UNORM",
    12 => "R16G16B16A16_UINT",
    13 => "R16G16B16A16_SNORM",
    14 => "R16G16B16A16_SINT",
    15 => "R32G32_TYPELESS",
    16 => "R32G32_FLOAT",
    17 => "R32G32_UINT",
    18 => "R32G32_SINT",
    19 => "R32G8X24_TYPELESS",
    20 => "D32_FLOAT_S8X24_UINT",
    21 => "R32_FLOAT_X8X24_TYPELESS",
    22 => "X32_TYPELESS_G8X24_UINT",
    23 => "R10G10B10A2_TYPELESS",
    24 => "R10G10B10A2_UNORM",
    25 => "R10G10B10A2_UINT",
    26 => "R11G11B10_FLOAT",
    27 => "R8G8B8A8_TYPELESS",
    28 => "R8G8B8A8_UNORM",
    29 => "R8G8B8A8_UNORM_SRGB",
    30 => "R8G8B8A8_UINT",
    31 => "R8G8B8A8_SNORM",
    32 => "R8G8B8A8_SINT",
    33 => "R16G16_TYPELESS",
    34 => "R16G16_FLOAT",
    35 => "R16G16_UNORM",
    36 => "R16G16_UINT",
    37 => "R16G16_SNORM",
    38 => "R16G16_SINT",
    39 => "R32_TYPELESS",
    40 => "D32_FLOAT",
    41 => "R32_FLOAT",
    42 => "R32_UINT",
    43 => "R32_SINT",
    44 => "R24G8_TYPELESS",
    45 => "D24_UNORM_S8_UINT",
    46 => "R24_UNORM_X8_TYPELESS",
    47 => "X24_TYPELESS_G8_UINT",
    48 => "R8G8_TYPELESS",
    49 => "R8G8_UNORM",
    50 => "R8G8_UINT",
    51 => "R8G8_SNORM",
    52 => "R8G8_SINT",
    53 => "R16_TYPELESS",
    54 => "R16_FLOAT",
    55 => "D16_UNORM",
    56 => "R16_UNORM",
    57 => "R16_UINT",
    58 => "R16_SNORM",
    59 => "R16_SINT",
    60 => "R8_TYPELESS",
    61 => "R8_UNORM",
    62 => "R8_UINT",
    63 => "R8_SNORM",
    64 => "R8_SINT",
    65 => "A8_UNORM",
    66 => "R1_UNORM",
    67 => "R9G9B9E5_SHAREDEXP",
    68 => "R8G8_B8G8_UNORM",
    69 => "G8R8_G8B8_UNORM",
    70 => "BC1_TYPELESS",
    71 => "BC1_UNORM",
    72 => "BC1_UNORM_SRGB",
    73 => "BC2_TYPELESS",
    74 => "BC2_UNORM",
    75 => "BC2_UNORM_SRGB",
    76 => "BC3_TYPELESS",
    77 => "BC3_UNORM",
    78 => "BC3_UNORM_SRGB",
    79 => "BC4_TYPELESS",
    80 => "BC4_UNORM",
    81 => "BC4_SNORM",
    82 => "BC5_TYPELESS",
    83 => "BC5_UNORM",
    84 => "BC5_SNORM",
    85 => "B5G6R5_UNORM",
    86 => "B5G5R5A1_UNORM",
    87 => "B8G8R8A8_UNORM",
    88 => "B8G8R8X8_UNORM",
    89 => "R10G10B10_XR_BIAS_A2_UNORM",
    90 => "B8G8R8A8_TYPELESS",
    91 => "B8G8R8A8_UNORM_SRGB",
    92 => "B8G8R8X8_TYPELESS",
    93 => "B8G8R8X8_UNORM_SRGB",
    94 => "BC6H_TYPELESS",
    95 => "BC6H_UF16",
    96 => "BC6H_SF16",
    97 => "BC7_TYPELESS",
    98 => "BC7_UNORM",
    99 => "BC7_UNORM_SRGB",
    100 => "AYUV",
    101 => "Y410",
    102 => "Y416",
    103 => "NV12",
    104 => "P010",
    105 => "P016",
    106 => "420_OPAQUE",
    107 => "YUY2",
    108 => "Y210",
    109 => "Y216",
    110 => "NV11",
    111 => "AI44",
    112 => "IA44",
    113 => "P8",
    114 => "A8P8",
    115 => "B4G4R4A4_UNORM",
    130 => "P208",
    131 => "V208",
    132 => "V408",
    189 => "SAMPLER_FEEDBACK_MIN_MIP_OPAQUE",
    190 => "SAMPLER_FEEDBACK_MIP_REGION_USED_OPAQUE",
    191 => "A4B4G4R4_UNORM",
    0xFFFFFFFF => "FORCE_UINT"
  }

  @fourcc %{
    "DXT1" => 71,
    "DXT2" => 74,
    "DXT3" => 74,
    "DXT4" => 77,
    "DXT5" => 77,
    "ATI1" => 80,
    "BC4U" => 80,
    "BC4S" => 81,
    "ATI2" => 83,
    "BC5U" => 83,
    "BC5S" => 84,
    "RXGB" => 77,
    "BC6H" => 95,
    "RGBG" => 68,
    "GRGB" => 69,
    "YUY2" => 107
  }

  # Historical numeric FourCC convention, explicitly ambiguous with DXGI IDs.
  @numeric %{
    36 => {"A16B16G16R16", 11},
    110 => {"Q16W16V16U16", 13},
    111 => {"R16F", 54},
    112 => {"G16R16F", 34},
    113 => {"A16B16G16R16F", 10},
    114 => {"R32F", 41},
    115 => {"G32R32F", 16},
    116 => {"A32B32G32R32F", 2}
  }

  @rgb_masks %{
    {32, 0x000000FF, 0x0000FF00, 0x00FF0000, 0xFF000000} => 28,
    {32, 0x00FF0000, 0x0000FF00, 0x000000FF, 0xFF000000} => 87,
    {32, 0x00FF0000, 0x0000FF00, 0x000000FF, 0} => 88,
    {32, 0x000003FF, 0x000FFC00, 0x3FF00000, 0xC0000000} => 24,
    {16, 0xF800, 0x07E0, 0x001F, 0} => 85,
    {16, 0x7C00, 0x03E0, 0x001F, 0x8000} => 86,
    {16, 0x0F00, 0x00F0, 0x000F, 0xF000} => 115
  }

  @doc "Maps a DX10 enum or legacy pixel specification to its nominal storage layout."
  @spec parse(map(), map() | nil) :: map()
  def parse(_, %{dxgi_format: code}), do: dxgi(code, :dx10)

  def parse(%{flags: flags, fourcc: "UYVY"}, nil) when (flags &&& 4) != 0,
    do: %{
      name: "UYVY",
      legacy_name: "UYVY",
      source: :fourcc,
      layout: {:packed, 2, 4},
      compression: nil
    }

  def parse(%{flags: flags, fourcc: fourcc, fourcc_code: code}, nil) when (flags &&& 4) != 0 do
    cond do
      Map.has_key?(@fourcc, fourcc) ->
        dxgi(Map.fetch!(@fourcc, fourcc), :fourcc) |> Map.put(:legacy_name, fourcc)

      Map.has_key?(@numeric, code) ->
        {name, dxgi_code} = Map.fetch!(@numeric, code)

        dxgi(dxgi_code, :numeric_fourcc)
        |> Map.merge(%{legacy_name: "D3DFMT_" <> name, ambiguous_numeric_fourcc: true})

      true ->
        %{name: nil, source: :fourcc, layout: nil, compression: nil}
    end
  end

  def parse(%{flags: flags, bits_per_pixel: bpp}, nil)
      when (flags &&& 0x20) != 0 and bpp in [8, 16] do
    %{
      name: if(bpp == 8, do: "P8", else: "A8P8"),
      source: :legacy_palette,
      layout: {:linear, bpp},
      compression: nil
    }
  end

  def parse(%{flags: flags}, nil) when (flags &&& 0x80) != 0,
    do: %{name: nil, source: :legacy, layout: nil, compression: nil}

  def parse(%{flags: flags, bits_per_pixel: bpp} = pf, nil) do
    cond do
      (flags &&& 0x40) != 0 -> rgb_format(pf)
      (flags &&& 0x20000) != 0 -> luminance_format(pf)
      (flags &&& 2) != 0 -> linear("ALPHA", bpp)
      (flags &&& 0x80000) != 0 -> linear("BUMP_DUDV", bpp)
      (flags &&& 0x40000) != 0 -> linear("BUMP_LUMINANCE", bpp)
      (flags &&& 0x200) != 0 -> linear("YUV_MASKS", bpp)
      true -> %{name: nil, source: :legacy, layout: nil, compression: nil}
    end
  end

  defp rgb_format(%{
         bits_per_pixel: 24,
         masks: %{red: 0xFF0000, green: 0xFF00, blue: 0xFF, alpha: 0}
       }),
       do: linear("B8G8R8", 24)

  defp rgb_format(%{
         bits_per_pixel: 24,
         masks: %{red: 0xFF, green: 0xFF00, blue: 0xFF0000, alpha: 0}
       }),
       do: linear("R8G8B8", 24)

  defp rgb_format(%{bits_per_pixel: bits, masks: %{red: r, green: g, blue: b, alpha: a}}) do
    case Map.get(@rgb_masks, {bits, r, g, b, a}) do
      nil -> linear("RGB_MASKS", bits)
      code -> dxgi(code, :legacy_masks)
    end
  end

  defp luminance_format(%{bits_per_pixel: 8, masks: %{red: 0xFF, alpha: 0}}),
    do: dxgi(61, :legacy_masks)

  defp luminance_format(%{bits_per_pixel: 16, masks: %{red: 0xFFFF, alpha: 0}}),
    do: dxgi(56, :legacy_masks)

  defp luminance_format(%{bits_per_pixel: bits}), do: linear("LUMINANCE_MASKS", bits)

  defp linear(name, bits) when bits in 1..128,
    do: %{name: name, source: :legacy_masks, layout: {:linear, bits}, compression: nil}

  defp linear(name, _), do: %{name: name, source: :legacy_masks, layout: nil, compression: nil}

  defp dxgi(code, source) do
    name =
      case Map.get(@dxgi_names, code) do
        nil -> nil
        short -> "DXGI_FORMAT_" <> short
      end

    %{
      name: name,
      source: source,
      dxgi_format: code,
      layout: layout(code),
      compression: compression(code)
    }
  end

  defp compression(code) when code in 70..72, do: :bc1
  defp compression(code) when code in 73..75, do: :bc2
  defp compression(code) when code in 76..78, do: :bc3
  defp compression(code) when code in 79..81, do: :bc4
  defp compression(code) when code in 82..84, do: :bc5
  defp compression(code) when code in 94..96, do: :bc6h
  defp compression(code) when code in 97..99, do: :bc7
  defp compression(_), do: nil

  defp layout(code) when code in 1..4, do: {:linear, 128}
  defp layout(code) when code in 5..8, do: {:linear, 96}
  defp layout(code) when code in 9..22 or code == 102, do: {:linear, 64}

  defp layout(code) when code in 23..47 or code == 67 or code in 87..93 or code in [100, 101],
    do: {:linear, 32}

  defp layout(code) when code in 48..59 or code in [85, 86, 114, 115, 191], do: {:linear, 16}
  defp layout(code) when code in 60..65 or code in 111..113, do: {:linear, 8}
  defp layout(66), do: {:linear, 1}
  defp layout(code) when code in 70..72 or code in 79..81, do: {:block, 8}
  defp layout(code) when code in 73..78 or code in 82..84 or code in 94..99, do: {:block, 16}
  defp layout(code) when code in [68, 69, 107], do: {:packed, 2, 4}
  defp layout(code) when code in [108, 109], do: {:packed, 2, 8}
  defp layout(103), do: {:planar_420, 2}
  defp layout(code) when code in [104, 105], do: {:planar_420, 4}
  defp layout(110), do: :nv11
  defp layout(130), do: :p208
  defp layout(_), do: nil

  @doc "Returns nominal row and slice pitches for a known tight layout."
  @spec pitches(term(), pos_integer(), pos_integer()) ::
          {non_neg_integer(), non_neg_integer()} | nil
  def pitches({:linear, bits}, w, h), do: row_pitch(div(w * bits + 7, 8), h)
  def pitches({:block, bytes}, w, h), do: row_pitch(div(w + 3, 4) * bytes, div(h + 3, 4))

  def pitches({:packed, pixels, bytes}, w, h),
    do: row_pitch(div(w + pixels - 1, pixels) * bytes, h)

  def pitches({:planar_420, bytes}, w, h), do: row_pitch(div(w + 1, 2) * bytes, h + div(h + 1, 2))
  def pitches(:nv11, w, h), do: row_pitch(div(w + 3, 4) * 4, h * 2)
  def pitches(:p208, w, h), do: row_pitch(div(w + 1, 2) * 2, h * 2)
  def pitches(_, _, _), do: nil

  defp row_pitch(bytes, rows), do: {bytes, bytes * rows}
end
