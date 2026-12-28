defmodule FormatParser.Font.FNT do
  @moduledoc """
  Windows 2.x/3.x FNT header and bounded glyph-table inventory used by
  FON resources. No bitmap or vector stroke payload is decoded or returned.
  """
  import Bitwise
  alias FormatParser.Document.RTFText
  alias FormatParser.Font.{FNTGlyphs, SFNT}

  @doc "Parses a font resource, including declared size, names and aggregate glyph metadata."
  @spec parse(binary()) :: {map() | nil, list()}
  def parse(data) do
    with {:ok, header, tail} <- common(data),
         header_size = if(header.version == 0x200, do: 118, else: 148),
         true <- header.declared_size >= header_size and header.declared_size <= byte_size(data),
         true <- header.pixel_height > 0 and header.character_count > 0,
         {:ok, extra} <- extra(tail, header.version) do
      font = Map.merge(header, extra)
      font = Map.put(font, :header_size, header_size)
      bounded = binary_part(data, 0, font.declared_size)
      {inventory, glyph_warn} = FNTGlyphs.parse(bounded, font)
      minimum = FNTGlyphs.names_start(font)
      {face, face_warn} = font_name(bounded, font, inventory, minimum, :face)
      {device, device_warn} = font_name(bounded, font, inventory, minimum, :device)
      font = Map.merge(font, %{face: face, device: device, glyph_inventory: inventory})

      warnings =
        header_warnings(font) ++ Enum.reject([face_warn, device_warn, glyph_warn], &is_nil/1)

      {font, warnings}
    else
      _ -> {nil, [:invalid_or_truncated_fnt_header]}
    end
  end

  @doc "Reads the common 109-byte font-directory header without following FNT-relative offsets."
  @spec common(binary()) :: {:ok, map(), binary()} | :error
  def common(
        <<version::little-16, size::little-32, copyright::binary-60, type::little-16,
          points::little-16, vres::little-16, hres::little-16, ascent::little-16,
          internal::little-16, external::little-16, italic, underline, strike, weight::little-16,
          charset, width::little-16, height::little-16, pitch, avg::little-16,
          max_width::little-16, first, last, default, break_char, width_bytes::little-16,
          device::little-32, face::little-32, rest::binary>>
      )
      when version in [0x200, 0x300] do
    count = max(0, last - first + 1)

    value = %{
      version: version,
      declared_size: size,
      copyright: fixed_string(copyright),
      type_flags: type,
      outline_type: if(band(type, 1) == 0, do: :bitmap, else: :vector),
      external_bitmap: band(type, 4) != 0,
      device_realized: band(type, 0x80) != 0,
      point_size: points,
      horizontal_resolution: hres,
      vertical_resolution: vres,
      ascent: ascent,
      internal_leading: internal,
      external_leading: external,
      italic: italic != 0,
      underline: underline != 0,
      strikeout: strike != 0,
      weight: weight,
      charset: charset,
      charset_name: charset_name(charset),
      pixel_width: width,
      pixel_height: height,
      pitch_and_family: pitch,
      variable_pitch: band(pitch, 1) != 0,
      family: family(bsr(pitch, 4)),
      average_width: avg,
      maximum_width: max_width,
      first_character: first,
      last_character: last,
      character_count: count,
      default_character_index: default,
      default_character: if(default < count, do: first + default),
      break_character_index: break_char,
      break_character: if(break_char < count, do: first + break_char),
      width_bytes: width_bytes,
      device_offset: device,
      face_offset: face
    }

    {:ok, value, rest}
  end

  def common(_), do: :error

  defp extra(<<ptr::little-32, bits::little-32, reserved, _::binary>>, 0x200),
    do:
      {:ok,
       %{
         bitmap_pointer_present: ptr != 0,
         bits_offset: bits,
         reserved: reserved,
         format_flags: nil
       }}

  defp extra(
         <<ptr::little-32, bits::little-32, reserved, flags::little-32, a::little-signed-16,
           b::little-16, c::little-signed-16, color::little-32, reserved1::binary-16, _::binary>>,
         0x300
       ) do
    {:ok,
     %{
       bitmap_pointer_present: ptr != 0,
       bits_offset: bits,
       reserved: reserved,
       format_flags: flags,
       format_flag_names: format_flags(flags),
       a_space: a,
       b_space: b,
       c_space: c,
       color_table_offset: color,
       reserved_fields_nonzero: reserved1 != <<0::128>>
     }}
  end

  defp extra(_, _), do: :error

  defp format_flags(flags) do
    values = [
      {1, :fixed},
      {2, :proportional},
      {4, :abc_fixed},
      {8, :abc_proportional},
      {16, :one_color},
      {32, :sixteen_color},
      {64, :two_hundred_fifty_six_color},
      {128, :rgb_color}
    ]

    for {mask, label} <- values, band(flags, mask) != 0, do: label
  end

  defp family(index),
    do:
      Map.get(
        %{
          0 => :dont_care,
          1 => :roman,
          2 => :swiss,
          3 => :modern,
          4 => :script,
          5 => :decorative
        },
        index,
        :unknown
      )

  defp charset_name(index),
    do:
      Map.get(
        %{
          0 => :ansi,
          1 => :default,
          2 => :symbol,
          77 => :mac,
          128 => :shift_jis,
          129 => :hangul,
          130 => :johab,
          134 => :gb2312,
          136 => :big5,
          161 => :greek,
          162 => :turkish,
          163 => :vietnamese,
          177 => :hebrew,
          178 => :arabic,
          186 => :baltic,
          204 => :russian,
          222 => :thai,
          238 => :east_european,
          255 => :oem
        },
        index,
        :unknown
      )

  defp header_warnings(font) do
    checks = [
      {font.default_character == nil, :invalid_fnt_default_character},
      {font.break_character == nil, :invalid_fnt_break_character},
      {font.weight > 1000, :invalid_fnt_weight},
      {font.outline_type == :bitmap and rem(font.width_bytes, 2) != 0, :unaligned_fnt_bitmap_row},
      {font.ascent > font.pixel_height, :invalid_fnt_ascent},
      {font.outline_type == :vector and rem(font.bits_offset, 2) != 0,
       :unaligned_fnt_vector_data},
      {font.reserved != 0 or font[:reserved_fields_nonzero] == true, :nonzero_fnt_reserved}
    ]

    for {true, warning} <- checks, do: warning
  end

  defp font_name(data, font, inventory, minimum, field) do
    offset = if field == :face, do: font.face_offset, else: font.device_offset

    if is_nil(inventory) and not font.external_bitmap and offset > font.bits_offset and
         font.bits_offset >= minimum,
       do: {nil, {field, :unverified_fnt_name_extent}},
       else: string_at(data, offset, minimum, field)
  end

  defp string_at(_, 0, _, :device), do: {nil, nil}

  defp string_at(data, offset, minimum, field)
       when offset >= minimum and offset < byte_size(data) do
    bytes = binary_part(data, offset, min(1024, byte_size(data) - offset))

    case terminated(bytes) do
      {:ok, text, _} -> {text, nil}
      :error -> {nil, {field, :invalid_fnt_name}}
    end
  end

  defp string_at(_, _, _, field), do: {nil, {field, :invalid_fnt_name_offset}}

  @doc "Reads a bounded NUL-terminated legacy label and the remaining bytes."
  @spec terminated(binary()) :: {:ok, binary(), binary()} | :error
  def terminated(data) do
    prefix = binary_part(data, 0, min(byte_size(data), 1024))

    case :binary.match(prefix, <<0>>) do
      {size, 1} ->
        <<text::binary-size(size), 0, rest::binary>> = data
        {:ok, RTFText.decode_bytes(text, 1252), rest}

      :nomatch ->
        :error
    end
  end

  defp fixed_string(data) do
    case terminated(data) do
      {:ok, text, _} -> text
      :error -> RTFText.decode_bytes(data, 1252)
    end
  end
end
