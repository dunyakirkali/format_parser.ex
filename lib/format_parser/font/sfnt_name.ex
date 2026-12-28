defmodule FormatParser.Font.SFNTName do
  @moduledoc """
  Bounded SFNT name and language-tag records. Selects stable primary
  names while retaining localized records, not raw undecodable bytes.
  """
  alias FormatParser.Document.RTFText
  alias FormatParser.Font.SFNT
  @max_names 2048
  @max_tags 256
  @max_string 16_384
  @budget 262_144
  @labels %{
    0 => :copyright,
    1 => :family,
    2 => :subfamily,
    3 => :unique_identifier,
    4 => :full_name,
    5 => :version,
    6 => :postscript_name,
    7 => :trademark,
    8 => :manufacturer,
    9 => :designer,
    10 => :description,
    11 => :vendor_url,
    12 => :designer_url,
    13 => :license,
    14 => :license_url,
    16 => :typographic_family,
    17 => :typographic_subfamily,
    18 => :compatible_full_name,
    19 => :sample_text,
    20 => :postscript_cid_name,
    21 => :wws_family,
    22 => :wws_subfamily,
    23 => :light_background_palette,
    24 => :dark_background_palette,
    25 => :variation_postscript_prefix
  }

  @doc "Parses a name table, with a preferred name per ID and bounded raw record descriptors."
  @spec parse(binary() | nil) :: {map(), list()}
  def parse(<<format::16, count::16, storage::16, rest::binary>> = data)
      when format in [0, 1] and count <= @max_names and count * 12 <= byte_size(rest) and
             storage >= 6 + count * 12 and storage <= byte_size(data) do
    <<records::binary-size(count * 12), tag_data::binary>> = rest
    {tags, warnings} = language_tags(format, tag_data, data, storage, count)

    {items, {_, ws}} =
      Enum.map_reduce(
        for(<<p::16, e::16, l::16, id::16, len::16, offset::16 <- records>>,
          do: {p, e, l, id, len, offset}
        ),
        {@budget, warnings},
        &record(data, storage, tags, &1, &2)
      )

    best = preferred(items)

    labels =
      Map.new(for {id, label} <- @labels, value = best[id], is_binary(value), do: {label, value})

    {%{
       format: format,
       record_count: count,
       language_tags: tags,
       records: items,
       by_id: best,
       preferred: labels
     }, Enum.uniq(ws)}
  end

  def parse(nil), do: {%{}, [:missing_sfnt_name]}
  def parse(_), do: {%{}, [:invalid_sfnt_name]}

  defp language_tags(0, _, _, _, _), do: {%{}, []}

  defp language_tags(1, <<n::16, records::binary>>, data, storage, count)
       when n <= @max_tags and n * 4 <= byte_size(records) and storage >= 8 + count * 12 + n * 4 do
    <<entries::binary-size(n * 4), _::binary>> = records
    pairs = for <<len::16, offset::16 <- entries>>, do: {len, offset}

    Enum.with_index(pairs, 0x8000)
    |> Enum.reduce({%{}, []}, fn {{len, offset}, id}, {acc, warnings} ->
      value = if len <= 256, do: decode(SFNT.slice(data, storage + offset, len), :utf16)

      if is_binary(value),
        do: {Map.put(acc, id, value), warnings},
        else: {acc, [:invalid_sfnt_language_tag | warnings]}
    end)
  end

  defp language_tags(_, _, _, _, _), do: {%{}, [:invalid_sfnt_language_tags]}

  defp record(data, storage, tags, {p, e, l, id, len, offset}, {budget, warnings}) do
    mode = encoding(p, e)
    {value, budget, warning} = value(data, storage + offset, len, mode, budget)

    descriptor = %{
      platform_id: p,
      encoding_id: e,
      language_id: l,
      language_tag: tags[l],
      name_id: id,
      label: @labels[id],
      length: len,
      encoding: mode,
      value: value
    }

    {descriptor, {budget, if(warning, do: [warning | warnings], else: warnings)}}
  end

  defp value(_, _, _, :unsupported, budget), do: {nil, budget, nil}

  defp value(_, _, len, _, budget) when len > @max_string or len > budget,
    do: {nil, budget, :sfnt_name_text_limit}

  defp value(data, offset, len, mode, budget) do
    case decode(SFNT.slice(data, offset, len), mode) do
      value when is_binary(value) -> {value, budget - len, nil}
      _ -> {nil, budget - len, :invalid_sfnt_name_string}
    end
  end

  defp encoding(0, _), do: :utf16
  defp encoding(3, e) when e in [0, 1, 10], do: :utf16
  defp encoding(1, 0), do: :mac_roman
  defp encoding(2, 0), do: :ascii
  defp encoding(2, 1), do: :utf16
  defp encoding(2, 2), do: :latin1
  defp encoding(_, _), do: :unsupported

  defp decode(nil, _), do: nil

  defp decode(data, :utf16) when rem(byte_size(data), 2) == 0 do
    case :unicode.characters_to_binary(data, {:utf16, :big}, :utf8) do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  defp decode(data, :mac_roman), do: RTFText.decode_bytes(data, 10_000)
  defp decode(data, :latin1), do: RTFText.decode_bytes(data, 28_591)
  defp decode(data, :ascii), do: if(Enum.all?(:binary.bin_to_list(data), &(&1 < 128)), do: data)
  defp decode(_, _), do: nil

  defp preferred(items) do
    items
    |> Enum.filter(&(is_binary(&1.value) and &1.value != ""))
    |> Enum.sort_by(&priority/1)
    |> Enum.reduce(%{}, &Map.put_new(&2, &1.name_id, &1.value))
  end

  defp priority(%{language_tag: tag}) when tag in ["en", "en-US", "en-GB"], do: 0
  defp priority(%{platform_id: 3, language_id: 0x409}), do: 1
  defp priority(%{platform_id: 0}), do: 2
  defp priority(%{platform_id: 1, language_id: 0}), do: 3
  defp priority(%{platform_id: 3}), do: 4
  defp priority(_), do: 5
end
