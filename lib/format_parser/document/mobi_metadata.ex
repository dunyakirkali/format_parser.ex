defmodule FormatParser.Document.MOBIMetadata do
  @moduledoc false
  import Bitwise

  @max_header 65_536
  @max_exth 4 * 1024 * 1024
  @max_tags 4096
  @max_title 65_536

  # Offsets below are relative to the record, not the MOBI marker.
  @fields [
    type: 24,
    encoding_code: 28,
    unique_id: 32,
    version: 36,
    orthographic_index: 40,
    inflection_index: 44,
    names_index: 48,
    keys_index: 52,
    extra_index_0: 56,
    extra_index_1: 60,
    extra_index_2: 64,
    extra_index_3: 68,
    extra_index_4: 72,
    extra_index_5: 76,
    first_non_text_record: 80,
    full_name_offset: 84,
    full_name_length: 88,
    locale: 92,
    dictionary_input_language: 96,
    dictionary_output_language: 100,
    minimum_version: 104,
    first_image_record: 108,
    huffman_record_index: 112,
    huffman_record_count: 116,
    datp_record_index: 120,
    datp_record_count: 124,
    exth_flags: 128,
    drm_offset: 168,
    drm_count: 172,
    drm_size: 176,
    drm_flags: 180,
    fcis_index: 200,
    fcis_count: 204,
    flis_index: 208,
    flis_count: 212,
    srcs_index: 224,
    srcs_count: 228,
    ncx_index: 244,
    datp_index: 256
  ]

  @text_tags %{
    1 => :drm_server_id,
    2 => :drm_commerce_id,
    3 => :drm_ebookbase_id,
    99 => :title,
    100 => :author,
    101 => :publisher,
    102 => :imprint,
    103 => :description,
    104 => :isbn,
    105 => :subject,
    106 => :publication_date,
    107 => :review,
    108 => :contributor,
    109 => :rights,
    110 => :subject_code,
    111 => :dc_type,
    112 => :source,
    113 => :asin,
    117 => :adult,
    118 => :retail_price,
    119 => :retail_currency,
    122 => :fixed_layout,
    123 => :book_type,
    124 => :orientation_lock,
    126 => :original_resolution,
    127 => :zero_gutter,
    128 => :zero_margin,
    129 => :kf8_cover_uri,
    132 => :region_magnification,
    150 => :lending_enabled,
    200 => :dictionary_name,
    501 => :content_type,
    502 => :last_update,
    503 => :updated_title,
    504 => :content_key,
    505 => :content_reference,
    506 => :title_language,
    507 => :title_direction,
    510 => :secondary_title,
    511 => :secondary_title_language,
    512 => :secondary_title_direction,
    515 => :author_language,
    516 => :author_direction,
    519 => :author_type,
    520 => :publisher_language,
    521 => :publisher_direction,
    524 => :language,
    525 => :writing_mode,
    526 => :creator_string,
    527 => :page_progression,
    528 => :override_fonts,
    531 => :dictionary_input_language,
    532 => :dictionary_output_language,
    534 => :input_source,
    535 => :creator_build_revision
  }
  @number_tags %{
    115 => :sample,
    116 => :start_reading_offset,
    121 => :kf8_header_record,
    125 => :resource_count,
    131 => :resource_offset,
    201 => :cover_offset,
    202 => :thumbnail_offset,
    203 => :fake_cover,
    204 => :creator_software,
    205 => :creator_major,
    206 => :creator_minor,
    207 => :creator_build,
    401 => :clipping_limit,
    402 => :publisher_limit,
    404 => :text_to_speech_disabled
  }

  @doc "Reads PalmDOC, MOBI and EXTH metadata within a single database record."
  @spec parse(binary()) :: {map(), [term()]}
  def parse(
        <<compression::16, reserved::16, text_length::32, count::16, record_size::16,
          encryption::16, unknown::16, tail::binary>> = record
      ) do
    palm = %{
      compression_code: compression,
      compression: compression_name(compression),
      reserved: reserved,
      text_length: text_length,
      text_record_count: count,
      text_record_size: record_size,
      encryption_code: encryption,
      encrypted: encryption != 0,
      reserved_end: unknown
    }

    parse_mobi(tail, record, %{palmdoc: palm})
  end

  def parse(_), do: {%{}, [:truncated_palmdoc_header]}

  defp compression_name(1), do: :none
  defp compression_name(2), do: :palmdoc
  defp compression_name(17_480), do: :huff_cdic
  defp compression_name(_), do: :unknown

  defp parse_mobi(<<"MOBI", length::32, _::binary>> = tail, record, base)
       when length >= 24 and length <= @max_header and length <= byte_size(tail) do
    <<header::binary-size(length), rest::binary>> = tail
    mobi = header_fields(binary_part(record, 0, 16 + length), header, length)
    {title, title_warnings} = full_name(record, mobi)
    {tags, exth, warnings} = exth(rest, mobi)
    grouped = group_tags(tags)
    metadata = %{mobi_header: mobi, full_name: title, exth: exth, metadata: grouped}
    {Map.merge(base, metadata), title_warnings ++ warnings}
  end

  defp parse_mobi(<<"MOBI", _::binary>>, _, base), do: {base, [:invalid_mobi_header_length]}
  defp parse_mobi(_, _, base), do: {base, [:missing_mobi_header]}

  defp header_fields(record_header, header, length) do
    fields =
      Enum.reduce(@fields, %{}, fn {key, offset}, fields ->
        if offset + 4 <= byte_size(record_header) do
          <<value::32>> = binary_part(record_header, offset, 4)
          Map.put(fields, key, value)
        else
          fields
        end
      end)

    fields
    |> Map.merge(%{length: length, raw: :binary.copy(header)})
    |> Map.put(:encoding, encoding_name(fields[:encoding_code]))
    |> Map.put(:exth_present, (Map.get(fields, :exth_flags, 0) &&& 0x40) != 0)
    |> version_fields(record_header)
  end

  defp version_fields(%{version: 8} = fields, data) do
    fields
    |> add_field(data, :fdst_index, 192, 4)
    |> add_field(data, :fdst_section_count, 196, 4)
    |> add_field(data, :fragment_index, 248, 4)
    |> add_field(data, :skeleton_index, 252, 4)
    |> add_field(data, :guide_index, 260, 4)
    |> add_field(data, :extra_flags, 242, 2)
  end

  defp version_fields(fields, data) do
    fields
    |> add_field(data, :first_text_record, 192, 2)
    |> add_field(data, :last_text_record, 194, 2)
    |> add_field(data, :extra_flags, 242, 2)
  end

  defp add_field(fields, data, key, offset, bytes) do
    if offset + bytes <= byte_size(data) do
      Map.put(fields, key, :binary.decode_unsigned(binary_part(data, offset, bytes)))
    else
      fields
    end
  end

  defp encoding_name(1252), do: :windows_1252
  defp encoding_name(65_001), do: :utf8
  defp encoding_name(65_002), do: :utf16
  defp encoding_name(_), do: :unknown

  defp full_name(record, %{full_name_offset: offset, full_name_length: size, length: length} = h)
       when size > 0 do
    if offset >= 16 + length and size <= @max_title and offset + size <= byte_size(record) do
      raw = binary_part(record, offset, size) |> :binary.copy()
      {%{raw: raw, value: text(raw, h.encoding)}, []}
    else
      {nil, [:invalid_full_name_range]}
    end
  end

  defp full_name(_, _), do: {nil, []}

  defp exth(<<"EXTH", length::32, count::32, tail::binary>>, mobi)
       when length >= 12 and length <= @max_exth and length - 12 <= byte_size(tail) and
              count <= @max_tags do
    <<body::binary-size(length - 12), _::binary>> = tail
    {tags, warnings} = tags(body, count, mobi.encoding, [])
    {tags, %{length: length, declared_count: count, records: tags}, warnings}
  end

  defp exth(<<"EXTH", _::binary>>, _), do: {[], nil, [:invalid_exth_header]}
  defp exth(_, %{exth_present: true}), do: {[], nil, [:missing_exth_header]}
  defp exth(_, _), do: {[], nil, []}

  defp tags(_, 0, _, acc), do: {Enum.reverse(acc), []}

  defp tags(<<id::32, size::32, tail::binary>>, count, encoding, acc)
       when size >= 8 and size - 8 <= byte_size(tail) do
    <<raw::binary-size(size - 8), rest::binary>> = tail
    raw = :binary.copy(raw)
    {name, value} = tag_value(id, raw, encoding)
    tag = %{id: id, name: name, length: size, raw: raw, value: value}
    tags(rest, count - 1, encoding, [tag | acc])
  end

  defp tags(_, _, _, acc), do: {Enum.reverse(acc), [:invalid_exth_record]}

  defp tag_value(id, raw, encoding) do
    cond do
      Map.has_key?(@text_tags, id) -> {@text_tags[id], text(raw, encoding)}
      Map.has_key?(@number_tags, id) -> {@number_tags[id], integer_value(raw)}
      true -> {nil, raw}
    end
  end

  defp integer_value(raw) when byte_size(raw) in [1, 2, 4, 8],
    do: :binary.decode_unsigned(raw)

  defp integer_value(raw), do: raw

  defp group_tags(tags) do
    tags
    |> Enum.reject(&is_nil(&1.name))
    |> Enum.group_by(& &1.name, & &1.value)
  end

  defp text(raw, :utf8), do: if(String.valid?(raw), do: raw, else: nil)
  defp text(raw, :windows_1252), do: cp1252(raw)
  defp text(raw, _), do: raw

  # CP1252 differs from Latin-1 in the 0x80–0x9F range. Undefined
  # bytes are replaced in the display value; original bytes are retained.
  @cp1252 {
    0x20AC,
    0xFFFD,
    0x201A,
    0x0192,
    0x201E,
    0x2026,
    0x2020,
    0x2021,
    0x02C6,
    0x2030,
    0x0160,
    0x2039,
    0x0152,
    0xFFFD,
    0x017D,
    0xFFFD,
    0xFFFD,
    0x2018,
    0x2019,
    0x201C,
    0x201D,
    0x2022,
    0x2013,
    0x2014,
    0x02DC,
    0x2122,
    0x0161,
    0x203A,
    0x0153,
    0xFFFD,
    0x017E,
    0x0178
  }

  defp cp1252(raw) do
    for <<b <- raw>>, into: <<>> do
      point = if b in 0x80..0x9F, do: elem(@cp1252, b - 0x80), else: b
      <<point::utf8>>
    end
  end
end
