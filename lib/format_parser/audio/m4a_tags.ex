defmodule FormatParser.Audio.M4ATags do
  @moduledoc """
  iTunes/QuickTime tagged metadata, keyed metadata, artwork, chapters and ID3.
  """

  alias FormatParser.Audio.ID3
  alias FormatParser.Audio.M4ABoxes, as: Boxes

  @tag_limit 1024
  @key_limit 4096
  @value_limit 65_536
  @xmp_uuid <<0xBE, 0x7A, 0xCF, 0xCB, 0x97, 0xA9, 0x42, 0xE8, 0x9C, 0x71, 0x99, 0x94, 0x91, 0xE3,
              0xAF, 0xAC>>

  @doc "Reads bounded metadata items from the movie and its tracks."
  @spec parse([map()]) :: map()
  def parse(boxes) do
    items =
      boxes
      |> Boxes.descendants("meta")
      |> Enum.take(32)
      |> Enum.flat_map(&metadata/1)
      |> Enum.take(@tag_limit)

    legacy_data =
      boxes
      |> Boxes.descendants("udta")
      |> Enum.take(32)
      |> Enum.flat_map(&legacy/1)
      |> Enum.take(@tag_limit)

    tags =
      Enum.reduce(items, %{}, fn item, acc ->
        values = Enum.map(item.values, & &1.value)
        Map.update(acc, item.key, values, &(&1 ++ values))
      end)

    tags = Enum.reduce(legacy_data, tags, &legacy_tag/2)

    %{
      items: items,
      tags: tags,
      chapters: boxes |> Boxes.descendants("chpl") |> Enum.take(16) |> Enum.map(&chapters/1),
      id3: boxes |> Boxes.descendants("ID32") |> Enum.take(8) |> Enum.map(&id3/1),
      xmp:
        boxes
        |> Boxes.descendants("uuid")
        |> Enum.filter(&(&1.uuid == @xmp_uuid))
        |> Enum.take(16)
        |> Enum.map(&Boxes.raw(&1.data)),
      legacy_user_data: legacy_data
    }
  end

  defp metadata(meta) do
    keys = keys(Boxes.child(meta, "keys"))
    ilst = Boxes.child(meta, "ilst")

    if ilst,
      do: ilst.children |> Enum.take(@tag_limit) |> Enum.map(&item(&1, keys, meta.offset)),
      else: []
  end

  defp keys(%{data: <<_::32, count::32, rest::binary>>}),
    do: key_entries(rest, min(count, @key_limit), 1, %{})

  defp keys(_), do: %{}

  defp key_entries(<<length::32, namespace::binary-size(4), rest::binary>>, count, index, acc)
       when count > 0 and length >= 8 and length - 8 <= byte_size(rest) do
    size = length - 8
    <<key::binary-size(size), next::binary>> = rest
    entry = %{namespace: :binary.copy(namespace), name: copy_prefix(key, 4096)}
    key_entries(next, count - 1, index + 1, Map.put(acc, index, entry))
  end

  defp key_entries(_, _, _, acc), do: acc

  defp item(box, keys, meta_offset) do
    <<index::32>> = box.type
    key_entry = keys[index]
    meaning = text_child(box, "mean")
    name = text_child(box, "name")
    key = item_key(box.type, key_entry, meaning, name)

    %{
      key: key,
      type: box.type,
      key_index: if(key_entry, do: index),
      namespace: if(key_entry, do: key_entry.namespace),
      meaning: meaning,
      name: name,
      offset: box.offset,
      meta_offset: meta_offset,
      values: box |> Boxes.children("data") |> Enum.take(32) |> Enum.map(&value(&1, box.type))
    }
  end

  defp item_key("----", _, meaning, name) when is_binary(meaning) and is_binary(name),
    do: "----:" <> meaning <> ":" <> name

  defp item_key(_, %{name: name}, _, _), do: name
  defp item_key(type, _, _, _), do: :unicode.characters_to_binary(type, :latin1)

  defp text_child(box, type) do
    case Boxes.data(Boxes.child(box, type)) do
      <<_::32, text::binary>> -> copy_prefix(text, 4096)
      _ -> nil
    end
  end

  defp value(%{data: <<version, type::24, locale::32, body::binary>>} = box, key) do
    %{
      version: version,
      data_type: type,
      locale: locale,
      size: byte_size(body),
      offset: box.data_offset + 8,
      value: decode(key, type, body),
      truncated: byte_size(body) > @value_limit
    }
  end

  defp value(box, _), do: %{value: Boxes.raw(box.data), incomplete: true, offset: box.offset}

  defp decode(key, _, <<_::16, index::16, count::16, _::binary>>) when key in ["trkn", "disk"],
    do: %{number: index, total: count}

  defp decode("gnre", _, <<genre::16>>), do: %{genre_id: genre}

  defp decode("covr", type, data) do
    %{
      kind: :artwork,
      mime_type: %{13 => "image/jpeg", 14 => "image/png", 27 => "image/bmp"}[type],
      byte_size: byte_size(data),
      raw: Boxes.raw(data)
    }
  end

  defp decode(_, 1, body), do: copy_prefix(body, @value_limit)
  defp decode(_, 2, body), do: utf16(copy_prefix(body, @value_limit))

  defp decode(_, 21, body) when byte_size(body) in 1..8 do
    width = bit_size(body)
    <<value::signed-size(width)>> = body
    value
  end

  defp decode(_, 22, body) when byte_size(body) in 1..8, do: :binary.decode_unsigned(body)
  defp decode(_, 23, <<value::float-32>>), do: value
  defp decode(_, 24, <<value::float-64>>), do: value
  defp decode(_, _, body), do: Boxes.raw(body)

  defp utf16(text) do
    case :unicode.characters_to_binary(text, {:utf16, :big}, :utf8) do
      binary when is_binary(binary) -> binary
      {_, good, _} -> good
    end
  end

  defp copy_prefix(data, limit),
    do: :binary.copy(binary_part(data, 0, min(byte_size(data), limit)))

  defp chapters(%{data: <<version, flags::24, _::32, count, rest::binary>>}) when version == 1 do
    entries = chapter_entries(rest, count, [])

    %{
      version: version,
      flags: flags,
      declared_count: count,
      entries: entries,
      complete: length(entries) == count
    }
  end

  defp chapters(%{data: <<0, flags::24, count, rest::binary>>}) do
    entries = chapter_entries(rest, count, [])

    %{
      version: 0,
      flags: flags,
      declared_count: count,
      entries: entries,
      complete: length(entries) == count
    }
  end

  defp chapters(box), do: Boxes.raw(box.data)

  defp chapter_entries(
         <<start::64, length, title::binary-size(length), rest::binary>>,
         count,
         acc
       )
       when count > 0 do
    entry = %{start_100ns: start, start_seconds: start / 10_000_000, title: :binary.copy(title)}
    chapter_entries(rest, count - 1, [entry | acc])
  end

  defp chapter_entries(_, _, acc), do: Enum.reverse(acc)

  defp id3(%{data: <<version, flags::24, language::16, rest::binary>>})
       when byte_size(rest) <= 1_048_576 do
    {tags, _} = ID3.leading(rest)
    %{version: version, flags: flags, language_raw: language, tags: tags}
  end

  defp id3(box), do: Boxes.raw(box.data)

  defp legacy(udta) do
    udta.children
    |> Enum.reject(&(&1.type in ["meta", "chpl", "ID32"]))
    |> Enum.map(&legacy_record/1)
  end

  defp legacy_record(box) do
    base = %{type: box.type, offset: box.offset, raw: Boxes.raw(box.data)}

    case box.type do
      <<0xA9, _::24>> -> Map.put(base, :text_records, legacy_text(box.data, 32, []))
      _ -> base
    end
  end

  defp legacy_text(<<length::16, lang::16, rest::binary>>, left, acc)
       when left > 0 and length <= byte_size(rest) do
    <<value::binary-size(length), tail::binary>> = rest

    record = %{
      language_raw: lang,
      text: copy_prefix(value, 4096),
      length: length,
      truncated: length > 4096
    }

    legacy_text(tail, left - 1, [record | acc])
  end

  defp legacy_text(_, _, acc), do: Enum.reverse(acc)

  defp legacy_tag(%{type: type, text_records: [_ | _] = records}, tags) do
    key = :unicode.characters_to_binary(type, :latin1)
    values = Enum.map(records, & &1.text)
    Map.update(tags, key, values, &(&1 ++ values))
  end

  defp legacy_tag(_, tags), do: tags
end
