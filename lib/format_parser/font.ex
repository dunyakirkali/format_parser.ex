defmodule FormatParser.Font do
  alias __MODULE__

  @moduledoc """
  A Font struct and functions.

  The Font struct contains the fields format, nature, and format-specific intrinsics.

  ## Supported Formats

  | Format | Extension | Description |
  |--------|-----------|-------------|
  | `:ttf` | .ttf | TrueType Font |
  | `:otf` | .otf | OpenType Font |
  | `:fon` | .fon | Windows bitmap font |
  | `:woff` | .woff | Web Open Font Format |
  | `:woff2` | .woff2 | Web Open Font Format 2 |

  TrueType, OpenType CFF and WOFF1 files provide detailed SFNT metadata in the intrinsics map.
  Windows FON libraries expose bounded NE/FNT and FONTDIR metadata.
  WOFF2 exposes container and table/collection directory metadata, but
  not Brotli-compressed inner SFNT data. See the format coverage guides for limits.

  ## Examples

      iex> {:ok, file} = File.read("priv/test.ttf")
      iex> FormatParser.parse(file).format
      :ttf

  """

  @typedoc """
  A struct representing a parsed font file.

  ## Fields

    * `:format` - The font format as an atom (e.g., `:ttf`, `:otf`, `:woff`), or `nil` if unknown
    * `:nature` - Always `:font` for font files
    * `:intrinsics` - Format-specific metadata (see FormatParser.Font.TTF)

  """
  @type t :: %Font{
          format: atom() | nil,
          nature: :font,
          intrinsics: map()
        }

  defstruct [:format, nature: :font, intrinsics: %{}]

  @doc """
  Parses a font file or result.

  - If given a tuple `{:error, file}` where `file` is a binary, attempts to parse the font from the file.
  - If given a binary `file`, attempts to parse the font from the file.
  - For any other input, returns the input as-is (passthrough for parser chain).

  ## Examples

      iex> {:ok, file} = File.read("priv/test.ttf")
      iex> FormatParser.Font.parse(file).format
      :ttf

      iex> FormatParser.Font.parse(%FormatParser.Image{})
      %FormatParser.Image{}

  """
  @spec parse({:error, binary()} | binary() | any()) :: any()
  def parse({:error, file}) when is_binary(file) do
    parse_font(file)
  end

  def parse(file) when is_binary(file) do
    parse_font(file)
  end

  def parse(result) do
    result
  end

  defp parse_font(file) do
    case file do
      <<0x4D, 0x5A, _::binary>> ->
        Font.FON.parse(file)

      <<0x00, 0x01, 0x00, 0x00, _::binary>> ->
        Font.TTF.parse(file)

      <<"true", count::16, _::binary>>
      when count in 1..1024 and byte_size(file) >= 12 + count * 16 ->
        Font.TTF.parse(file)

      <<"OTTO", _::binary>> ->
        parse_otf(file)

      <<"wOFF", _::binary>> ->
        Font.WOFF.parse(file)

      <<"wOF2", _::binary>> ->
        Font.WOFF2.parse(file)

      _ ->
        {:error, file}
    end
  end

  defp parse_otf(<<"OTTO", 0x00, _::binary>> = file),
    do: Font.TTF.parse_sfnt(file, :otf)

  defp parse_otf(<<"OTTO", count::16, _::binary>> = file)
       when count in 256..1024 and byte_size(file) >= 12 + count * 16,
       do: Font.TTF.parse_sfnt(file, :otf)

  defp parse_otf(file), do: {:error, file}
end
