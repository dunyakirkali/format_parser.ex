defmodule FormatParser.Document.OLEPS do
  @moduledoc """
  Bounded MS-OLEPS simple property set parser. Reads only recognized summary
  and custom sets, typed scalar metadata, dictionary names and opaque
  descriptors; no thumbnail, blob, linked property or stream payload.
  """
  alias FormatParser.Document.RTFText

  @summary <<0xE0, 0x85, 0x9F, 0xF2, 0xF9, 0x4F, 0x68, 0x10, 0xAB, 0x91, 8, 0, 0x2B, 0x27, 0xB3,
             0xD9>>
  @doc_summary <<2, 0xD5, 0xCD, 0xD5, 0x9C, 0x2E, 0x1B, 0x10, 0x93, 0x97, 8, 0, 0x2B, 0x2C, 0xF9,
                 0xAE>>
  @custom <<5, 0xD5, 0xCD, 0xD5, 0x9C, 0x2E, 0x1B, 0x10, 0x93, 0x97, 8, 0, 0x2B, 0x2C, 0xF9,
            0xAE>>
  @summary_names %{
    2 => :title,
    3 => :subject,
    4 => :author,
    5 => :keywords,
    6 => :comments,
    7 => :template,
    8 => :last_saved_by,
    9 => :revision_number,
    10 => :total_edit_time,
    11 => :last_printed,
    12 => :created,
    13 => :last_saved,
    14 => :page_count,
    15 => :word_count,
    16 => :character_count,
    17 => :thumbnail,
    18 => :application,
    19 => :security
  }
  @document_names %{
    2 => :category,
    3 => :presentation_target,
    4 => :byte_count,
    5 => :line_count,
    6 => :paragraph_count,
    7 => :slide_count,
    8 => :note_count,
    9 => :hidden_slide_count,
    10 => :multimedia_clip_count,
    11 => :scale_crop,
    12 => :heading_pairs,
    13 => :titles_of_parts,
    14 => :manager,
    15 => :company,
    16 => :links_dirty,
    17 => :characters_with_spaces,
    19 => :shared_document,
    20 => :link_base,
    22 => :hyperlinks_changed,
    23 => :application_version,
    24 => :digital_signature,
    26 => :content_type,
    27 => :content_status,
    28 => :language,
    29 => :document_version
  }
  @max_properties 1024
  @max_text 16_384

  @doc "Returns recognized property sets and parsing warnings from a simple property stream."
  @spec parse(binary()) :: {list(), list()}
  def parse(
        <<0xFFFE::little-16, version::little-16, system::little-32, _clsid::binary-16,
          count::little-32, rest::binary>> = data
      )
      when version in [0, 1] and count in 1..2 and byte_size(rest) >= count * 20 do
    <<directory::binary-size(count * 20), _::binary>> = rest
    entries = for <<fmtid::binary-16, offset::little-32 <- directory>>, do: {fmtid, offset}

    if valid_set_directory?(data, entries),
      do: parse_sets(data, entries, version, system),
      else: {[], [:invalid_oleps_set_directory]}
  end

  def parse(_), do: {[], [:invalid_oleps_header]}

  defp valid_set_directory?(data, entries) do
    ids = Enum.map(entries, &elem(&1, 0))
    offsets = entries |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    minimum = 28 + length(entries) * 20
    limits = Enum.drop(offsets, 1) ++ [byte_size(data)]

    length(ids) == length(Enum.uniq(ids)) and
      Enum.all?(Enum.zip(offsets, limits), fn {start, stop} ->
        case slice(data, start, 4) do
          <<size::little-32>> ->
            start >= minimum and rem(start, 4) == 0 and size >= 8 and start + size <= stop

          _ ->
            false
        end
      end)
  end

  defp parse_sets(data, entries, version, system) do
    Enum.reduce(entries, {[], []}, fn {fmtid, offset}, {sets, warnings} ->
      case parse_set(data, fmtid, offset, length(entries)) do
        {:ok, set, ws} ->
          {[Map.merge(set, %{version: version, system_identifier: system}) | sets],
           ws ++ warnings}

        {:error, warning} ->
          {sets, [warning | warnings]}
      end
    end)
    |> then(fn {sets, warnings} -> {Enum.reverse(sets), Enum.uniq(warnings)} end)
  end

  defp parse_set(data, fmtid, offset, count) do
    kind = kind(fmtid)

    with true <- not is_nil(kind),
         true <- offset >= 28 + count * 20 and rem(offset, 4) == 0,
         <<size::little-32, n::little-32>> <- slice(data, offset, 8),
         true <- n <= @max_properties and size >= 8 + n * 8,
         section when is_binary(section) <- slice(data, offset, size),
         {:ok, entries} <- properties(section, n) do
      codepage = codepage(entries)

      {dictionary, dw} =
        if kind == :custom, do: dictionary(Map.get(entries, 0), codepage), else: {%{}, []}

      {values, warnings} = values(entries, kind, dictionary, codepage)

      {:ok, %{kind: kind, codepage: codepage, property_count: n, properties: values},
       dw ++ warnings}
    else
      _ -> {:error, :invalid_oleps_set}
    end
  end

  defp kind(@summary), do: :summary
  defp kind(@doc_summary), do: :document_summary
  defp kind(@custom), do: :custom
  defp kind(_), do: nil

  defp properties(section, n) do
    <<_::binary-8, pairs::binary-size(n * 8), _::binary>> = section
    offsets = for <<id::little-32, offset::little-32 <- pairs>>, do: {offset, id}
    ordered = Enum.sort(offsets)
    ids = Enum.map(ordered, &elem(&1, 1))
    positions = Enum.map(ordered, &elem(&1, 0))

    if length(Enum.uniq(ids)) == n and length(Enum.uniq(positions)) == n and
         Enum.all?(positions, &(&1 >= 8 + n * 8 and &1 < byte_size(section) and rem(&1, 4) == 0)) do
      ends = Enum.drop(positions, 1) ++ [byte_size(section)]

      {:ok,
       Map.new(Enum.zip(ordered, ends), fn {{start, id}, stop} ->
         {id, binary_part(section, start, stop - start)}
       end)}
    else
      {:error, :invalid_oleps_offsets}
    end
  end

  defp codepage(entries) do
    case entries[1] do
      <<2::little-16, _::16, cp::little-16, _::binary>> -> cp
      _ -> 1252
    end
  end

  defp values(entries, kind, dictionary, cp) do
    Enum.reduce(entries, {%{}, []}, fn {id, data}, acc ->
      value_entry(acc, kind, id, name(kind, id, dictionary), data, cp)
    end)
  end

  defp value_entry(acc, _, _, nil, _, _), do: acc

  defp value_entry({acc, warnings}, kind, id, key, data, cp) do
    {value, warning} = property(data, cp, kind, key)
    warnings = if warning, do: [warning | warnings], else: warnings

    {key, value} =
      if kind == :custom, do: {id, Map.merge(value, %{id: id, name: key})}, else: {key, value}

    {Map.put(acc, key, value), warnings}
  end

  defp name(:summary, id, _), do: @summary_names[id]
  defp name(:document_summary, id, _), do: @document_names[id]

  defp name(:custom, id, dictionary) when id in 2..0x7FFFFFFF,
    do: dictionary[id] || "property_#{id}"

  defp name(_, _, _), do: nil

  defp property(<<type::little-16, _::16, data::binary>>, cp, kind, key) do
    {value, warning} = typed(type, data, cp, key)

    value =
      if kind == :summary and key == :total_edit_time and type == 64,
        do: duration(value),
        else: value

    {%{type: type, value: value}, warning}
  end

  defp property(_, _, _, _), do: {%{type: nil, value: nil}, :invalid_oleps_property}

  # Thumbnail, signature and heading/text vectors are never decoded as text.
  defp typed(type, data, _, key)
       when key in [:thumbnail, :digital_signature, :heading_pairs, :titles_of_parts],
       do: {opaque(type, data), nil}

  defp typed(2, <<n::little-signed-16, _::binary>>, _, _), do: {n, nil}
  defp typed(3, <<n::little-signed-32, _::binary>>, _, _), do: {n, nil}
  defp typed(4, <<n::little-float-32, _::binary>>, _, _), do: {n, nil}
  defp typed(5, <<n::little-float-64, _::binary>>, _, _), do: {n, nil}

  defp typed(6, <<n::little-signed-64, _::binary>>, _, _),
    do: {%{scaled_integer: n, decimal_places: 4}, nil}

  defp typed(7, <<n::little-float-64, _::binary>>, _, _) when n >= -657_434 and n <= 2_958_465,
    do: {automation_date(n), nil}

  defp typed(11, <<0::little-16, _::binary>>, _, _), do: {false, nil}
  defp typed(11, <<0xFFFF::little-16, _::binary>>, _, _), do: {true, nil}
  defp typed(16, <<n::signed-8, _::binary>>, _, _), do: {n, nil}
  defp typed(17, <<n, _::binary>>, _, _), do: {n, nil}
  defp typed(18, <<n::little-16, _::binary>>, _, _), do: {n, nil}
  defp typed(type, <<n::little-32, _::binary>>, _, _) when type in [19, 23], do: {n, nil}
  defp typed(20, <<n::little-signed-64, _::binary>>, _, _), do: {n, nil}
  defp typed(21, <<n::little-64, _::binary>>, _, _), do: {n, nil}
  defp typed(64, <<n::little-64, _::binary>>, _, _), do: {filetime(n), nil}
  defp typed(72, <<id::binary-16, _::binary>>, _, _), do: {Base.encode16(id, case: :lower), nil}
  defp typed(type, data, cp, _) when type in [8, 30], do: string(data, cp, 1)
  defp typed(31, data, _, _), do: string(data, 1200, 2)

  defp typed(type, data, _, _) when type in [65, 66, 67, 68, 69, 70, 71] or type >= 0x1000,
    do: {opaque(type, data), nil}

  defp typed(type, _, _, _) when type in [0, 1], do: {nil, nil}
  defp typed(_, _, _, _), do: {nil, :unsupported_or_invalid_oleps_type}

  defp opaque(type, data) do
    value =
      case data do
        <<n::little-32, _::binary>> -> n
        _ -> nil
      end

    %{opaque: true, encoded_bytes: byte_size(data), declared_length_or_count: value, type: type}
  end

  defp string(<<n::little-32, rest::binary>>, cp, unit) do
    size = n * unit

    if size <= @max_text and size <= byte_size(rest) and (cp != 1200 or rem(size, 2) == 0) do
      bytes = binary_part(rest, 0, size)
      value = RTFText.decode_bytes(bytes, cp) |> String.trim_trailing(<<0>>)

      warning =
        if cp == 1200 or RTFText.supported?(cp), do: nil, else: :unsupported_oleps_codepage

      {value, warning}
    else
      {nil, :oleps_string_limit_or_truncation}
    end
  end

  defp string(_, _, _), do: {nil, :invalid_oleps_string}

  defp dictionary(nil, _), do: {%{}, []}

  defp dictionary(<<n::little-32, rest::binary>>, cp) when n <= @max_properties,
    do: dictionary(rest, cp, n, %{})

  defp dictionary(_, _), do: {%{}, [:invalid_oleps_dictionary]}
  defp dictionary(_, _, 0, acc), do: {acc, []}

  defp dictionary(<<id::little-32, n::little-32, rest::binary>>, cp, left, acc) do
    size = n * if(cp == 1200, do: 2, else: 1)
    padded = if cp == 1200, do: div(size + 3, 4) * 4, else: size

    if size in 1..@max_text and padded <= byte_size(rest) and not Map.has_key?(acc, id) do
      name = RTFText.decode_bytes(binary_part(rest, 0, size), cp) |> String.trim_trailing(<<0>>)
      tail = binary_part(rest, padded, byte_size(rest) - padded)
      dictionary(tail, cp, left - 1, Map.put(acc, id, name))
    else
      {acc, [:invalid_oleps_dictionary]}
    end
  end

  defp dictionary(_, _, _, acc), do: {acc, [:invalid_oleps_dictionary]}

  @doc "Converts Windows FILETIME ticks to a UTC timestamp without interpreting zero as a real date."
  @spec filetime(non_neg_integer()) :: map()
  def filetime(n) do
    value =
      if n > 0 do
        case DateTime.from_unix(div(n - 116_444_736_000_000_000, 10), :microsecond) do
          {:ok, date} -> date
          _ -> nil
        end
      end

    %{ticks_100ns: n, utc: value}
  end

  defp automation_date(n) do
    days = trunc(n)
    microseconds = round(abs(n - days) * 86_400_000_000)

    local =
      NaiveDateTime.add(
        ~N[1899-12-30 00:00:00],
        days * 86_400_000_000 + microseconds,
        :microsecond
      )

    %{serial: n, local: local}
  end

  defp duration(%{ticks_100ns: n}), do: %{ticks_100ns: n, seconds: n / 10_000_000}
  defp duration(_), do: nil

  defp slice(data, offset, n) when offset >= 0 and n >= 0 and offset + n <= byte_size(data),
    do: binary_part(data, offset, n)

  defp slice(_, _, _), do: nil
end
