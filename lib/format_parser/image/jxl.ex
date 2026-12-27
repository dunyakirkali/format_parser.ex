defmodule FormatParser.Image.JXL do
  @moduledoc """
  Reads JPEG XL image metadata from both raw codestreams and ISO BMFF containers.

  Parses the size and image metadata headers (including color, extra channels
  and animation), box inventory, fragmented codestreams, and uncompressed Exif
  and XML metadata. Does not decode raster data, entropy-coded ICC profiles,
  compressed metadata or JPEG reconstruction data.
  """

  alias FormatParser.Image
  alias FormatParser.Image.{JXLBoxes, JXLHeader}

  @signature <<12::32, "JXL ", 0x0D, 0x0A, 0x87, 0x0A>>

  @doc "Extracts JPEG XL metadata, with warnings for incomplete or malformed headers."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(<<0xFF, 0x0A, _::binary>> = file) do
    image(
      file,
      %{container: false, codestream_bytes: byte_size(file), boxes: [], metadata_boxes: []},
      []
    )
  end

  def parse(<<@signature, _::binary>> = file) do
    {prefix, intrinsics, warnings} = JXLBoxes.parse(file)
    image(prefix, Map.put(intrinsics, :container, true), warnings)
  end

  def parse(file), do: {:error, file}

  defp image(data, intrinsics, warnings) do
    {header, header_warnings} = JXLHeader.parse(data)
    width = header[:width_px]
    height = header[:height_px]

    {display_width, display_height} =
      if header[:orientation] in 5..8, do: {height, width}, else: {width, height}

    intrinsics =
      intrinsics
      |> Map.merge(header)
      |> Map.merge(%{
        display_width_px: display_width,
        display_height_px: display_height,
        warnings: warnings ++ header_warnings
      })

    %Image{format: :jxl, width_px: width, height_px: height, intrinsics: intrinsics}
  end
end
