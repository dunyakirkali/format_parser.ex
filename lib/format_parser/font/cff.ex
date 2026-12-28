defmodule FormatParser.Font.CFF do
  @moduledoc """
  Compact Font Format 1 and 2 outline-table metadata. Bounded header, INDEX,
  DICT, charset, encoding and font-dictionary descriptors; no charstring or
  subroutine interpretation, variation blending, or embedded code execution.
  """
  import Bitwise
  alias FormatParser.Font.{CFFDict, CFFIndex, SFNT}
  @max_fonts 256
  @dict_bytes 65_536

  @doc "Reads the CFF/CFF2 outline table of an OpenType SFNT."
  @spec parse(map(), non_neg_integer() | nil) :: {map(), list()}
  def parse(state, glyphs) do
    case {SFNT.table(state, "CFF "), SFNT.table(state, "CFF2")} do
      {data, nil} when is_binary(data) -> result(data, 1, glyphs)
      {nil, data} when is_binary(data) -> result(data, 2, glyphs)
      {nil, nil} -> {%{cff: nil}, [:missing_or_unreadable_cff_table]}
      _ -> {%{cff: nil}, [:ambiguous_cff_tables]}
    end
  end

  defp result(data, version, glyphs) do
    case header(data, version) do
      {:ok, summary, dictionaries, strings} ->
        {fonts, warnings} =
          Enum.map_reduce(dictionaries, [], fn {name, dict}, acc ->
            {value, errors} = font(data, version, name, dict, strings, glyphs)
            {value, errors ++ acc}
          end)

        warnings =
          if length(fonts) == 1, do: warnings, else: [:invalid_otf_cff_font_count | warnings]

        {%{cff: Map.put(summary, :fonts, fonts)}, Enum.uniq(warnings)}

      :error ->
        {%{cff: %{version: version}}, [:invalid_cff_header_or_index]}
    end
  end

  defp header(<<1, minor, size, offset_size, _::binary>> = data, 1)
       when size >= 4 and offset_size in 1..4 do
    with {:ok, names} <- CFFIndex.read(data, size, 1),
         {:ok, tops} <- CFFIndex.read(data, names.finish, 1),
         true <- tops.count == 1 and tops.count == names.count,
         {:ok, strings} <- CFFIndex.read(data, tops.finish, 1),
         {:ok, global} <- CFFIndex.read(data, strings.finish, 1) do
      dictionaries =
        for n <- 0..(tops.count - 1) do
          name = data |> CFFIndex.object(names, n, 127) |> text()
          {name, CFFDict.parse(CFFIndex.object(data, tops, n, @dict_bytes), 1)}
        end

      {:ok,
       %{
         version: {1, minor},
         header_size: size,
         offset_size: offset_size,
         font_count: tops.count,
         name_index: CFFIndex.summary(names),
         top_dict_index: CFFIndex.summary(tops),
         string_index: CFFIndex.summary(strings),
         global_subroutines: CFFIndex.summary(global)
       }, dictionaries, strings}
    else
      _ -> :error
    end
  end

  defp header(<<2, minor, size, length::16, _::binary>> = data, 2) when size >= 5 do
    with top when is_binary(top) <- SFNT.slice(data, size, length),
         {:ok, global} <- CFFIndex.read(data, size + length, 2) do
      {:ok,
       %{
         version: {2, minor},
         header_size: size,
         font_count: 1,
         top_dict_length: length,
         global_subroutines: CFFIndex.summary(global)
       }, [{nil, CFFDict.parse(top, 2)}], nil}
    else
      _ -> :error
    end
  end

  defp header(_, _), do: :error

  defp font(_, _, name, :error, _, _), do: {%{name: name}, [:invalid_cff_top_dict]}

  defp font(data, version, name, {:ok, dict}, strings, glyphs) do
    charstrings = index(data, single(dict, 17), version)
    count = if charstrings, do: charstrings.count
    {charset, encoding} = legacy(data, version, dict, count)
    private = private(data, version, dict[18])
    {fds, fd_count} = font_dicts(data, version, single(dict, {12, 36}))
    fdselect = fd_selection(data, single(dict, {12, 37}), count, fd_count)
    vstore = variation_store(data, single(dict, 24), version)

    value = %{
      name: name,
      charstrings: charstrings,
      glyph_count: count,
      charstring_type: single(dict, {12, 6}) || 2,
      font_bounding_box: dict[5],
      font_matrix: dict[{12, 7}],
      fixed_pitch: single(dict, {12, 1}),
      italic_angle: single(dict, {12, 2}),
      underline_position: single(dict, {12, 3}),
      underline_thickness: single(dict, {12, 4}),
      cid: cid(data, strings, dict),
      strings: font_strings(data, strings, dict),
      charset: charset,
      encoding: encoding,
      private_dict: private,
      font_dict_count: fd_count,
      font_dicts: fds,
      fd_select: fdselect,
      variation_store: vstore
    }

    {value, validate(value, dict, version, glyphs)}
  end

  defp validate(value, dict, version, glyphs) do
    checks =
      [
        {is_nil(value.charstrings) or value.glyph_count == 0, :invalid_cff_charstrings},
        {is_integer(glyphs) and value.glyph_count != glyphs, :cff_glyph_count_mismatch},
        {value.charstring_type != 2, :unsupported_cff_charstring_type},
        {version == 1 and is_nil(value.charset), :invalid_cff_charset},
        {version == 1 and is_nil(value.cid) and is_nil(value.encoding), :invalid_cff_encoding},
        {Map.has_key?(dict, 18) and is_nil(value.private_dict), :invalid_cff_private_dict},
        {invalid_private?(value.private_dict), :invalid_cff_local_subroutines}
      ] ++ fd_checks(value, dict, version)

    for {true, warning} <- checks, do: warning
  end

  defp fd_checks(value, dict, version) do
    [
      {Map.has_key?(dict, {12, 36}) and is_nil(value.font_dict_count), :invalid_cff_fd_array},
      {version == 2 and is_nil(value.font_dict_count), :missing_cff2_fd_array},
      {Map.has_key?(dict, {12, 37}) and is_nil(value.fd_select), :invalid_cff_fd_select},
      {is_integer(value.font_dict_count) and value.font_dict_count > 1 and is_nil(value.fd_select),
       :missing_cff_fd_select},
      {Enum.any?(value.font_dicts, &invalid_font_dict?/1), :invalid_cff_font_dict},
      {version == 2 and Map.has_key?(dict, 24) and is_nil(value.variation_store),
       :invalid_cff2_variation_store}
    ]
  end

  defp invalid_private?(%{local_subroutine_offset: offset, local_subroutines: nil})
       when not is_nil(offset), do: true

  defp invalid_private?(_), do: false

  defp invalid_font_dict?(%{invalid: true}), do: true
  defp invalid_font_dict?(%{private_dict: private}), do: invalid_private?(private)
  defp invalid_font_dict?(_), do: false

  defp legacy(data, 1, dict, count) do
    charset = charset(data, single(dict, 15) || 0, count)
    encoding = if is_nil(dict[{12, 30}]), do: encoding(data, single(dict, 16) || 0)
    {charset, encoding}
  end

  defp legacy(_, _, _, _), do: {nil, nil}

  defp charset(_, offset, count) when offset in 0..2 and is_integer(count) do
    capacity = Enum.at([229, 166, 87], offset)

    if count <= capacity,
      do: %{
        predefined: Enum.at([:iso_adobe, :expert, :expert_subset], offset),
        glyph_count: count
      }
  end

  defp charset(data, offset, count)
       when is_integer(offset) and is_integer(count) and count >= 1 do
    case SFNT.slice(data, offset, 1) do
      <<0>> ->
        if SFNT.slice(data, offset + 1, (count - 1) * 2),
          do: %{format: 0, offset: offset, glyph_count: count}

      <<format>> when format in [1, 2] ->
        ranged_charset(data, offset, count, format)

      _ ->
        nil
    end
  end

  defp charset(_, _, _), do: nil

  defp ranged_charset(data, offset, count, format) do
    size = if format == 1, do: 3, else: 4

    case charset_ranges(data, offset + 1, count - 1, size, 0) do
      {:ok, ranges} -> %{format: format, offset: offset, glyph_count: count, range_count: ranges}
      :error -> nil
    end
  end

  defp charset_ranges(_, _, 0, _, ranges), do: {:ok, ranges}

  defp charset_ranges(data, offset, remaining, size, ranges) when remaining > 0 do
    case SFNT.slice(data, offset, size) do
      <<first::16, n::size((size - 2) * 8)>> when n < remaining and first + n <= 65_535 ->
        charset_ranges(data, offset + size, remaining - n - 1, size, ranges + 1)

      _ ->
        :error
    end
  end

  defp encoding(_, 0), do: %{predefined: :standard}
  defp encoding(_, 1), do: %{predefined: :expert}

  defp encoding(data, offset) do
    case SFNT.slice(data, offset, 2) do
      <<flags, n>> -> encoding_records(data, offset, band(flags, 127), n, band(flags, 128) != 0)
      _ -> nil
    end
  end

  defp encoding_records(data, offset, format, n, supplement) when format in [0, 1] do
    size = if format == 0, do: n, else: n * 2

    with bytes when is_binary(bytes) <- SFNT.slice(data, offset + 2, size),
         count = encoding_count(bytes, format),
         true <- count <= 256,
         extra when is_integer(extra) <- supplements(data, offset + 2 + size, supplement) do
      %{offset: offset, format: format, encoded_glyph_count: count, supplement_count: extra}
    else
      _ -> nil
    end
  end

  defp encoding_records(_, _, _, _, _), do: nil
  defp encoding_count(bytes, 0), do: byte_size(bytes)
  defp encoding_count(bytes, 1), do: Enum.sum(for <<_first, n <- bytes>>, do: n + 1)

  defp supplements(_, _, false), do: 0

  defp supplements(data, offset, true) do
    with <<count>> <- SFNT.slice(data, offset, 1),
         bytes when is_binary(bytes) <- SFNT.slice(data, offset + 1, count * 3),
         do: count
  end

  defp private(data, version, [size, offset])
       when is_integer(size) and size in 0..@dict_bytes and is_integer(offset) and offset >= 0 do
    with bytes when is_binary(bytes) <- SFNT.slice(data, offset, size),
         {:ok, dict} <- CFFDict.parse(bytes, version) do
      local = single(dict, 19)

      %{
        offset: offset,
        length: size,
        default_width: single(dict, 20),
        nominal_width: single(dict, 21),
        blue_values_count: length(dict[6] || []),
        other_blues_count: length(dict[7] || []),
        stem_snap_h_count: length(dict[{12, 12}] || []),
        stem_snap_v_count: length(dict[{12, 13}] || []),
        standard_width: single(dict, 10),
        standard_height: single(dict, 11),
        local_subroutine_offset: local,
        local_subroutines: local_subroutines(data, offset, size, local, version)
      }
    else
      _ -> nil
    end
  end

  defp private(_, _, _), do: nil

  defp local_subroutines(data, offset, size, local, version)
       when is_integer(local) and local >= size, do: index(data, offset + local, version)

  defp local_subroutines(_, _, _, _, _), do: nil

  defp font_dicts(data, version, offset) when is_integer(offset) and offset >= 0 do
    case CFFIndex.read(data, offset, version) do
      {:ok, %{count: count} = idx} when count in 1..@max_fonts ->
        records = for n <- 0..(count - 1), do: font_dict(data, version, idx, n)
        {records, count}

      _ ->
        {[], nil}
    end
  end

  defp font_dicts(_, _, _), do: {[], nil}

  defp font_dict(data, version, index, n) do
    case CFFDict.parse(CFFIndex.object(data, index, n, @dict_bytes), version) do
      {:ok, dict} ->
        %{
          index: n,
          font_name_sid: single(dict, {12, 38}),
          font_matrix: dict[{12, 7}],
          private_dict: private(data, version, dict[18])
        }

      :error ->
        %{index: n, invalid: true}
    end
  end

  defp fd_selection(data, offset, count, fds)
       when is_integer(offset) and is_integer(count) and is_integer(fds) do
    case SFNT.slice(data, offset, 1) do
      <<0>> ->
        fd_selection_array(data, offset, count, fds)

      <<3>> ->
        fd_ranges(data, offset, count, fds, 2, 1, 3)

      <<4>> ->
        fd_ranges(data, offset, count, fds, 4, 2, 4)

      _ ->
        nil
    end
  end

  defp fd_selection(_, _, _, _), do: nil

  defp fd_selection_array(data, offset, count, fds) do
    case SFNT.slice(data, offset + 1, count) do
      bytes when is_binary(bytes) ->
        if Enum.all?(:binary.bin_to_list(bytes), &(&1 < fds)),
          do: %{format: 0, glyph_count: count, offset: offset}

      _ ->
        nil
    end
  end

  defp fd_ranges(data, offset, count, fds, size, id_size, format) do
    with <<ranges::size(size * 8)>> when ranges in 1..65_535 <- SFNT.slice(data, offset + 1, size),
         bytes when is_binary(bytes) <-
           SFNT.slice(data, offset + 1 + size, ranges * (size + id_size)),
         <<sentinel::size(size * 8)>> when sentinel == count <-
           SFNT.slice(data, offset + 1 + size + byte_size(bytes), size),
         entries = for(<<first::size(size * 8), id::size(id_size * 8) <- bytes>>, do: {first, id}),
         true <- valid_fd_ranges?(entries, count, fds) do
      %{format: format, offset: offset, glyph_count: count, range_count: ranges}
    else
      _ -> nil
    end
  end

  defp valid_fd_ranges?([{0, _} | _] = entries, count, fds) do
    Enum.all?(entries, fn {first, id} -> first < count and id < fds end) and
      Enum.all?(Enum.zip(entries, tl(entries)), fn {{a, _}, {b, _}} -> a < b end)
  end

  defp valid_fd_ranges?(_, _, _), do: false

  defp variation_store(data, offset, 2) when is_integer(offset) and offset >= 0 do
    with <<size::16>> <- SFNT.slice(data, offset, 2),
         bytes when is_binary(bytes) <- SFNT.slice(data, offset + 2, size),
         <<1::16, region_offset::32, count::16, rest::binary>> <- bytes,
         true <- byte_size(rest) >= count * 4,
         <<axis_count::16, region_count::16>> <- SFNT.slice(bytes, region_offset, 4),
         true <- region_offset + 4 + axis_count * region_count * 6 <= size do
      %{
        offset: offset,
        length: size,
        axis_count: axis_count,
        region_count: region_count,
        item_data_count: count
      }
    else
      _ -> nil
    end
  end

  defp variation_store(_, _, _), do: nil

  defp cid(data, strings, dict) do
    case dict[{12, 30}] do
      [registry, ordering, supplement] ->
        %{
          registry: sid(data, strings, registry),
          ordering: sid(data, strings, ordering),
          supplement: supplement,
          cid_count: single(dict, {12, 34}),
          version: single(dict, {12, 31}),
          revision: single(dict, {12, 32})
        }

      _ ->
        nil
    end
  end

  defp font_strings(_, nil, _), do: %{}

  defp font_strings(data, strings, dict) do
    fields = %{
      version: 0,
      notice: 1,
      full_name: 2,
      family_name: 3,
      weight: 4,
      copyright: {12, 0}
    }

    Map.new(fields, fn {key, op} ->
      value = sid(data, strings, single(dict, op))
      {key, value}
    end)
  end

  defp sid(data, strings, value) when is_integer(value) and value >= 391 and is_map(strings),
    do: %{sid: value, value: data |> CFFIndex.object(strings, value - 391, 4096) |> text()}

  defp sid(_, _, value) when is_integer(value) and value in 0..390,
    do: %{sid: value, standard: true}

  defp sid(_, _, _), do: nil

  defp text(data) when is_binary(data) do
    if String.valid?(data) and not String.contains?(data, <<0>>), do: data
  end

  defp text(_), do: nil

  defp index(data, offset, version) when is_integer(offset) and offset > 0 do
    case CFFIndex.read(data, offset, version) do
      {:ok, index} -> Map.put(CFFIndex.summary(index), :offset, offset)
      :error -> nil
    end
  end

  defp index(_, _, _), do: nil

  defp single(dict, operator) do
    case dict[operator] do
      [value] -> value
      _ -> nil
    end
  end
end
