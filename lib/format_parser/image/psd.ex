defmodule FormatParser.Image.PSD do
  @moduledoc """
  Reads the Photoshop (PSD and PSB) file envelope and metadata without decoding
  composite or layer pixels. Unknown resource and layer blocks are inventoried;
  retained opaque metadata and record counts are bounded.
  """
  alias FormatParser.Image
  alias FormatParser.Image.{PSDLayers, PSDResources}

  @modes %{
    0 => :bitmap,
    1 => :grayscale,
    2 => :indexed,
    3 => :rgb,
    4 => :cmyk,
    7 => :multichannel,
    8 => :duotone,
    9 => :lab
  }

  @doc "Extracts Photoshop document metadata from a complete binary."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(
        <<"8BPS", version::16, reserved::binary-size(6), channels::16, height::32, width::32,
          depth::16, mode::16, rest::binary>> = file
      )
      when version in [1, 2] do
    max_dimension = if version == 1, do: 30_000, else: 300_000

    if width in 1..max_dimension and height in 1..max_dimension and channels in 1..56 and
         depth in [1, 8, 16, 32] do
      header = %{
        version: version,
        channels: channels,
        depth: depth,
        color_mode_code: mode,
        color_mode: Map.get(@modes, mode),
        reserved: reserved,
        file_size: byte_size(file)
      }

      warning = if reserved == <<0::48>>, do: [], else: [:nonzero_reserved_header]
      meta = sections(rest, 26, header, warning)

      %Image{
        format: if(version == 1, do: :psd, else: :psb),
        width_px: width,
        height_px: height,
        intrinsics: meta
      }
    else
      {:error, file}
    end
  end

  def parse(file), do: {:error, file}

  @doc false
  @spec section(binary(), 32 | 64) :: {:ok, binary(), binary()} | :error
  def section(data, bits) do
    with <<size::size(bits), rest::binary>> <- data,
         <<value::binary-size(size), tail::binary>> <- rest do
      {:ok, value, tail}
    else
      _ -> :error
    end
  end

  @doc false
  @spec compression(non_neg_integer()) :: atom() | nil
  def compression(code),
    do: Map.get(%{0 => :raw, 1 => :rle, 2 => :zip, 3 => :zip_prediction}, code)

  defp sections(data, offset, header, warnings) do
    case section(data, 32) do
      {:ok, color_data, rest} ->
        color = color_mode_data(header.color_mode, color_data)

        meta =
          Map.put(header, :color_mode_data, Map.merge(color, location(color_data, offset + 4)))

        image_resources(rest, offset + 4 + byte_size(color_data), meta, warnings)

      :error ->
        Map.put(header, :warnings, warnings ++ [:truncated_color_mode_data])
    end
  end

  defp image_resources(data, offset, meta, warnings) do
    case section(data, 32) do
      {:ok, resources, rest} ->
        parsed = PSDResources.parse(resources, offset + 4)

        next =
          Map.merge(
            meta,
            Map.put(parsed, :image_resources_section, location(resources, offset + 4))
          )

        layer_section(rest, offset + 4 + byte_size(resources), next, warnings ++ parsed.warnings)

      :error ->
        Map.put(meta, :warnings, warnings ++ [:truncated_image_resources])
    end
  end

  defp layer_section(data, offset, meta, warnings) do
    bits = if meta.version == 2, do: 64, else: 32

    case section(data, bits) do
      {:ok, layer_data, rest} ->
        parsed = PSDLayers.parse(layer_data, meta.version, offset + div(bits, 8))

        next =
          Map.merge(
            meta,
            Map.put(parsed, :layer_mask_section, location(layer_data, offset + div(bits, 8)))
          )

        image_data(
          rest,
          offset + div(bits, 8) + byte_size(layer_data),
          next,
          warnings ++ parsed.warnings
        )

      :error ->
        Map.put(meta, :warnings, warnings ++ [:truncated_layer_mask_section])
    end
  end

  defp image_data(<<code::16, pixels::binary>>, offset, meta, warnings) do
    info = %{
      compression_code: code,
      compression: compression(code),
      offset: offset + 2,
      length: byte_size(pixels)
    }

    warnings = if info.compression, do: warnings, else: warnings ++ [:unknown_compression]
    meta |> Map.put(:composite_image, info) |> Map.put(:warnings, warnings)
  end

  defp image_data(_, _, meta, warnings),
    do: Map.put(meta, :warnings, warnings ++ [:missing_composite_image])

  defp color_mode_data(
         :indexed,
         <<red::binary-size(256), green::binary-size(256), blue::binary-size(256)>>
       ) do
    palette =
      Enum.zip([:binary.bin_to_list(red), :binary.bin_to_list(green), :binary.bin_to_list(blue)])

    %{palette: palette}
  end

  defp color_mode_data(_, data) when byte_size(data) <= 65_536, do: %{data: :binary.copy(data)}
  defp color_mode_data(_, _), do: %{data: nil}

  defp location(data, offset), do: %{offset: offset, length: byte_size(data)}
end
