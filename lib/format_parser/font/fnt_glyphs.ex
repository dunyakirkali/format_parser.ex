defmodule FormatParser.Font.FNTGlyphs do
  @moduledoc """
  Aggregate Windows FNT glyph-table metadata. Bounded by the 8-bit
  character range; bitmap bytes and vector commands remain opaque.
  """
  import Bitwise
  alias FormatParser.Font.SFNT

  @doc "Reads widths and validated glyph extents without returning glyph contents."
  @spec parse(binary(), map()) :: {map() | nil, term()}
  def parse(_, %{external_bitmap: true}), do: {nil, :external_fnt_bitmap_not_read}

  def parse(data, %{outline_type: :bitmap} = font) do
    if band(font.format_flags || 0, 0xEC) == 0,
      do: bitmap(data, font),
      else: {nil, :unsupported_fnt_color_or_abc_glyphs}
  end

  def parse(data, font), do: vector(data, font)

  @doc "Returns the minimum name offset after the declared glyph table, excluding an optional bitmap sentinel."
  @spec names_start(map()) :: non_neg_integer()
  def names_start(%{outline_type: :bitmap} = font) do
    stride = if font.version == 0x200, do: 4, else: 6
    font.header_size + font.character_count * stride
  end

  def names_start(font) do
    stride = if font.variable_pitch, do: 4, else: 2
    font.header_size + (font.character_count + 1) * stride
  end

  defp bitmap(data, font) do
    stride = if font.version == 0x200, do: 4, else: 6
    count = font.character_count
    bytes = stride * count
    boundary = table_boundary(font, byte_size(data))

    with true <- font.header_size + bytes <= boundary,
         true <-
           font.bits_offset >= font.header_size + bytes and font.bits_offset <= byte_size(data),
         entries when is_binary(entries) <- SFNT.slice(data, font.header_size, bytes) do
      records = bitmap_records(entries, stride)
      sentinel = font.header_size + bytes + stride <= boundary
      bitmap_summary(records, font, byte_size(data), stride, sentinel)
    else
      _ -> {nil, :invalid_fnt_bitmap_table}
    end
  end

  defp bitmap_records(data, 4),
    do: for(<<width::little-16, offset::little-16 <- data>>, do: {width, offset})

  defp bitmap_records(data, 6),
    do: for(<<width::little-16, offset::little-32 <- data>>, do: {width, offset})

  defp bitmap_summary(records, font, size, stride, sentinel) do
    {widths, ranges} =
      Enum.unzip(
        Enum.map(records, fn {width, offset} ->
          {width, {offset, div(width + 7, 8) * font.pixel_height}}
        end)
      )

    valid =
      Enum.all?(ranges, fn {offset, length} ->
        length == 0 or
          (offset >= font.bits_offset and offset + length <= bitmap_boundary(font, size))
      end)

    if valid do
      lengths = Enum.map(ranges, &elem(&1, 1))

      value = %{
        entry_size: stride,
        entry_count: length(records),
        sentinel_present: sentinel,
        minimum_width: Enum.min(widths),
        maximum_width: Enum.max(widths),
        zero_width_count: Enum.count(widths, &(&1 == 0)),
        declared_glyph_bytes: Enum.sum(lengths),
        maximum_glyph_bytes: Enum.max(lengths)
      }

      {value, if(not sentinel, do: :missing_fnt_bitmap_sentinel)}
    else
      {nil, :invalid_fnt_glyph_extent}
    end
  end

  defp vector(data, font) do
    stride = if font.variable_pitch, do: 4, else: 2
    count = font.character_count + 1
    bytes = count * stride

    with true <- font.header_size + bytes <= table_boundary(font, byte_size(data)),
         true <-
           font.bits_offset >= font.header_size + bytes and font.bits_offset <= byte_size(data),
         entries when is_binary(entries) <- SFNT.slice(data, font.header_size, bytes) do
      records = vector_records(entries, stride, font.pixel_width)
      vector_summary(records, font, byte_size(data), stride)
    else
      _ -> {nil, :invalid_fnt_vector_table}
    end
  end

  defp vector_records(data, 2, width), do: for(<<offset::little-16 <- data>>, do: {offset, width})

  defp vector_records(data, 4, _),
    do: for(<<offset::little-16, width::little-16 <- data>>, do: {offset, width})

  defp vector_summary(records, font, size, stride) do
    {offsets, widths} = Enum.unzip(records)
    lengths = Enum.zip_with(offsets, tl(offsets), &(&2 - &1))
    first = List.first(offsets)
    finish = List.last(offsets)

    if Enum.all?(lengths, &(&1 >= 0)) and font.bits_offset + finish <= bitmap_boundary(font, size) do
      widths = Enum.drop(widths, -1)

      {%{
         entry_size: stride,
         entry_count: length(lengths),
         sentinel_present: true,
         minimum_width: Enum.min(widths),
         maximum_width: Enum.max(widths),
         zero_width_count: Enum.count(widths, &(&1 == 0)),
         declared_glyph_bytes: finish - first,
         maximum_glyph_bytes: Enum.max(lengths)
       }, nil}
    else
      {nil, :invalid_fnt_vector_extent}
    end
  end

  defp table_boundary(font, size) do
    [font.device_offset, font.face_offset, font.bits_offset, size]
    |> Enum.filter(&(&1 > 0))
    |> Enum.min()
  end

  defp bitmap_boundary(font, size) do
    [font.device_offset, font.face_offset, font[:color_table_offset] || 0, size]
    |> Enum.filter(&(&1 > font.bits_offset))
    |> Enum.min(fn -> size end)
  end
end
