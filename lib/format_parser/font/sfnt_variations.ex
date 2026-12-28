defmodule FormatParser.Font.SFNTVariations do
  @moduledoc """
  SFNT variable-font design axes, named instances, STAT and avar metadata.
  No outline deltas, interpolated geometry or item variation evaluation.
  """
  alias FormatParser.Font.SFNT
  @max_axes 64
  @max_instances 256
  @max_values 512
  @max_maps 128

  @doc "Reads present variation metadata with localized name references."
  @spec parse(map(), map()) :: {map(), list()}
  def parse(state, names) do
    parsers = [{"fvar", &fvar(&1, names)}, {"STAT", &stat(&1, names)}, {"avar", &avar/1}]

    Enum.reduce(parsers, {%{}, []}, fn {tag, fun}, {acc, warnings} ->
      case SFNT.table(state, tag) do
        nil ->
          {acc, warnings}

        data ->
          {value, warning} = fun.(data)
          {Map.put(acc, tag, value), if(warning, do: [{tag, warning} | warnings], else: warnings)}
      end
    end)
  end

  defp fvar(
         <<1::16, minor::16, offset::16, _reserved::16, count::16, axis_size::16, instances::16,
           instance_size::16, _::binary>> = data,
         names
       )
       when count <= @max_axes and axis_size >= 20 and instances <= @max_instances and
              offset >= 16 and
              instance_size >= 4 + count * 4 do
    bytes = count * axis_size

    with axes_data when is_binary(axes_data) <- SFNT.slice(data, offset, bytes),
         instance_data when is_binary(instance_data) <-
           SFNT.slice(data, offset + bytes, instances * instance_size) do
      axes = for <<record::binary-size(axis_size) <- axes_data>>, do: axis(record, names)

      values =
        for <<record::binary-size(instance_size) <- instance_data>>,
          do: instance(record, axes, names)

      valid = Enum.all?(axes, &(&1.minimum <= &1.default and &1.default <= &1.maximum))

      {%{
         version: {1, minor},
         axis_count: count,
         instance_count: instances,
         axes: axes,
         instances: values
       }, if(valid, do: nil, else: :invalid_sfnt_variation_axis)}
    else
      _ -> {%{}, :invalid_sfnt_fvar}
    end
  end

  defp fvar(_, _), do: {%{}, :invalid_sfnt_fvar}

  defp axis(
         <<tag::binary-4, min::signed-32, default::signed-32, max::signed-32, flags::16, id::16,
           _::binary>>,
         names
       ) do
    %{
      tag: SFNT.tag(tag),
      minimum: SFNT.fixed(min),
      default: SFNT.fixed(default),
      maximum: SFNT.fixed(max),
      flags: flags,
      name_id: id,
      name: names[id]
    }
  end

  defp instance(<<id::16, flags::16, rest::binary>>, axes, names) do
    bytes = length(axes) * 4
    <<coords::binary-size(bytes), tail::binary>> = rest
    values = for <<n::signed-32 <- coords>>, do: SFNT.fixed(n)

    ps =
      case tail do
        <<n::16, _::binary>> when n != 0xFFFF -> n
        _ -> nil
      end

    %{
      name_id: id,
      name: names[id],
      flags: flags,
      postscript_name_id: ps,
      postscript_name: names[ps],
      coordinates: Map.new(Enum.zip(Enum.map(axes, & &1.tag), values))
    }
  end

  defp stat(
         <<1::16, minor::16, axis_size::16, axes::16, axes_offset::32, values::16, offsets::32,
           tail::binary>> = data,
         names
       )
       when minor in 0..2 and axis_size >= 8 and axes <= @max_axes and values <= @max_values do
    header = %{
      minor: minor,
      axis_size: axis_size,
      axes: axes,
      axes_offset: axes_offset,
      values: values,
      offsets: offsets,
      fallback: if(minor >= 1, do: u16(tail, 0))
    }

    stat_data(data, header, names)
  end

  defp stat(_, _), do: {%{}, :invalid_sfnt_stat}

  defp stat_data(data, h, names) do
    minimum = if h.minor >= 1, do: 20, else: 18

    with true <- h.minor == 0 or is_integer(h.fallback),
         true <- h.axes == 0 or h.axes_offset >= minimum,
         true <- h.values == 0 or h.offsets >= minimum,
         axis_data when is_binary(axis_data) <-
           SFNT.slice(data, h.axes_offset, h.axes * h.axis_size),
         value_offsets when is_binary(value_offsets) <- SFNT.slice(data, h.offsets, h.values * 2) do
      stat_records(data, h, names, axis_data, value_offsets)
    else
      _ -> {%{}, :invalid_sfnt_stat}
    end
  end

  defp stat_records(data, h, names, axis_data, value_offsets) do
    size = h.axis_size
    axis_records = for <<record::binary-size(size) <- axis_data>>, do: stat_axis(record, names)

    {records, valid} =
      for(<<relative::16 <- value_offsets>>, do: relative)
      |> Enum.map_reduce(true, fn relative, acc ->
        value =
          if relative >= h.values * 2, do: stat_value(data, h.offsets + relative, names, h.axes)

        {value, acc and is_map(value)}
      end)

    {%{
       version: {1, h.minor},
       axis_count: h.axes,
       axis_value_count: h.values,
       axes: axis_records,
       values: Enum.reject(records, &is_nil/1),
       elided_fallback_name_id: h.fallback,
       elided_fallback_name: names[h.fallback]
     }, if(valid, do: nil, else: :invalid_sfnt_stat_value)}
  end

  defp stat_axis(<<tag::binary-4, id::16, order::16, _::binary>>, names),
    do: %{tag: SFNT.tag(tag), name_id: id, name: names[id], ordering: order}

  defp stat_value(data, offset, names, axes) do
    case SFNT.slice(data, offset, min(20, max(byte_size(data) - offset, 0))) do
      <<1::16, axis::16, flags::16, id::16, value::signed-32, _::binary>> when axis < axes ->
        %{
          format: 1,
          axis_index: axis,
          flags: flags,
          name_id: id,
          name: names[id],
          value: SFNT.fixed(value)
        }

      <<2::16, axis::16, flags::16, id::16, nominal::signed-32, min::signed-32, max::signed-32>>
      when axis < axes ->
        %{
          format: 2,
          axis_index: axis,
          flags: flags,
          name_id: id,
          name: names[id],
          nominal: SFNT.fixed(nominal),
          minimum: SFNT.fixed(min),
          maximum: SFNT.fixed(max)
        }

      <<3::16, axis::16, flags::16, id::16, value::signed-32, linked::signed-32, _::binary>>
      when axis < axes ->
        %{
          format: 3,
          axis_index: axis,
          flags: flags,
          name_id: id,
          name: names[id],
          value: SFNT.fixed(value),
          linked_value: SFNT.fixed(linked)
        }

      <<4::16, count::16, flags::16, id::16, _::binary>> when count <= axes ->
        stat_multi(data, offset, count, flags, id, names, axes)

      _ ->
        nil
    end
  end

  defp stat_multi(data, offset, count, flags, id, names, axes) do
    case SFNT.slice(data, offset + 8, count * 6) do
      records when is_binary(records) ->
        values =
          for <<index::16, n::signed-32 <- records>>,
            do: %{axis_index: index, value: SFNT.fixed(n)}

        if Enum.all?(values, &(&1.axis_index < axes)),
          do: %{format: 4, flags: flags, name_id: id, name: names[id], values: values}

      _ ->
        nil
    end
  end

  defp avar(<<major::16, minor::16, _::16, count::16, rest::binary>>)
       when major in [1, 2] and count <= @max_axes do
    {maps, tail, valid} = avar_maps(rest, count, [])
    extra = if major == 2, do: avar_extra(tail), else: %{}

    {%{version: {major, minor}, axis_count: count, segment_maps: maps, variation_store: extra},
     if(valid, do: nil, else: :invalid_sfnt_avar)}
  end

  defp avar(_), do: {%{}, :invalid_sfnt_avar}

  defp avar_maps(rest, 0, acc), do: {Enum.reverse(acc), rest, true}

  defp avar_maps(<<n::16, rest::binary>>, count, acc)
       when n <= @max_maps and n * 4 <= byte_size(rest) do
    <<records::binary-size(n * 4), tail::binary>> = rest

    pairs =
      for <<from::signed-16, to::signed-16 <- records>>,
        do: %{from: SFNT.f2dot14(from), to: SFNT.f2dot14(to)}

    avar_maps(tail, count - 1, [pairs | acc])
  end

  defp avar_maps(rest, _, acc), do: {Enum.reverse(acc), rest, false}

  defp avar_extra(<<map::32, store::32, _::binary>>),
    do: %{axis_index_map_offset: map, item_variation_store_offset: store}

  defp avar_extra(_), do: %{}

  defp u16(data, offset) do
    case SFNT.slice(data, offset, 2) do
      <<n::16>> -> n
      _ -> nil
    end
  end
end
