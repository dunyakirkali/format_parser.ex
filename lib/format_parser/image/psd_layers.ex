defmodule FormatParser.Image.PSDLayers do
  @moduledoc false
  import Bitwise
  alias FormatParser.Image.{PSD, PSDResources}
  @psb_long_keys ~w(LMsk Lr16 Lr32 Layr Mt16 Mt32 Mtrn Alph FMsk lnk2 FEid FXid PxSD)
  @layer_limit 1024
  @tag_limit 128
  @layer_budget 8192
  @global_budget 16 * 1024 * 1024
  @doc false
  @spec parse(binary(), 1 | 2, non_neg_integer()) :: map()
  def parse(<<>>, _, _), do: %{layers: [], layer_count: 0, warnings: []}

  def parse(data, version, offset) do
    bits = length_bits(version)

    with {:ok, layer_info, rest} <- PSD.section(data, bits),
         {:ok, global_mask, tags} <- PSD.section(rest, 32) do
      layer = layer_info(layer_info, version, offset + div(bits, 8))
      tag_offset = offset + byte_size(data) - byte_size(tags)
      {additional, tag_warnings} = tags(tags, version, tag_offset, @global_budget)
      result = select_layers(layer, additional, version, tags, tag_offset)

      Map.merge(result, %{
        global_mask: global_mask(global_mask),
        document_tags: additional,
        warnings: Enum.uniq(result.warnings ++ tag_warnings)
      })
    else
      _ -> %{layers: [], warnings: [:truncated_layer_information]}
    end
  end

  defp length_bits(2), do: 64
  defp length_bits(_), do: 32

  defp select_layers(layer, tags, version, raw_tags, base) do
    # 16/32-bit documents can store their records in an alternate layer-info tag.
    alternates = Enum.filter(tags, &(&1.key in ["Layr", "Lr16", "Lr32"]))

    case {layer.layers, alternates} do
      {[], [%{length: length, offset: offset, key: key} | _]} ->
        data = binary_part(raw_tags, offset - base, length)
        layer_info(data, version, offset) |> Map.put(:layer_info_source, key)

      _ ->
        Map.put(layer, :layer_info_source, :primary)
    end
  end

  defp layer_info(<<>>, _, _),
    do: %{layers: [], layer_count: 0, merged_transparency: false, warnings: []}

  defp layer_info(<<signed_count::signed-16, records::binary>>, version, offset)
       when abs(signed_count) <= @layer_limit do
    count = abs(signed_count)

    case records(records, count, version, offset + 2, [], []) do
      {:ok, layers, tail, warnings} ->
        {updated, channel_warnings} =
          channel_data(layers, tail, offset + 2 + byte_size(records) - byte_size(tail))

        %{
          layers: updated,
          layer_count: count,
          merged_transparency: signed_count < 0,
          warnings: Enum.uniq(warnings ++ channel_warnings)
        }

      {:error, partial, warnings} ->
        %{
          layers: partial,
          layer_count: count,
          merged_transparency: signed_count < 0,
          warnings: warnings
        }
    end
  end

  defp layer_info(<<count::signed-16, _::binary>>, _, _),
    do: %{
      layers: [],
      layer_count: abs(count),
      merged_transparency: count < 0,
      warnings: [:layer_count_limit_reached]
    }

  defp layer_info(_, _, _), do: %{layers: [], warnings: [:truncated_layer_count]}

  defp records(data, 0, _, _, acc, warnings), do: {:ok, Enum.reverse(acc), data, warnings}

  defp records(data, count, version, offset, acc, warnings) do
    case record(data, version, offset) do
      {:ok, layer, rest, layer_warnings} ->
        records(
          rest,
          count - 1,
          version,
          offset + byte_size(data) - byte_size(rest),
          [layer | acc],
          layer_warnings ++ warnings
        )

      :error ->
        {:error, Enum.reverse(acc), warnings ++ [:truncated_layer_record]}
    end
  end

  defp record(
         <<top::signed-32, left::signed-32, bottom::signed-32, right::signed-32, count::16,
           rest::binary>> = data,
         version,
         offset
       )
       when count <= 64 do
    bits = length_bits(version)
    channel_bytes = count * (2 + div(bits, 8))

    with <<channel_data::binary-size(channel_bytes), "8BIM", blend::binary-size(4), opacity,
           clipping, flags, filler, tail::binary>> <- rest,
         {:ok, extra, remaining} <- PSD.section(tail, 32) do
      channels =
        for <<id::signed-16, size::size(bits) <- channel_data>>, do: %{id: id, length: size}

      layer = %{
        top: top,
        left: left,
        bottom: bottom,
        right: right,
        width_px: right - left,
        height_px: bottom - top,
        channels: channels,
        blend_mode: blend,
        opacity: opacity,
        clipping: clipping,
        flags: flags,
        transparency_protected: (flags &&& 1) != 0,
        hidden: (flags &&& 2) != 0,
        pixel_data_irrelevant: (flags &&& 24) == 24,
        filler: filler
      }

      extra_offset = offset + byte_size(data) - byte_size(remaining) - byte_size(extra)
      {metadata, warnings} = extra(extra, version, extra_offset)
      {:ok, Map.merge(layer, metadata), remaining, warnings}
    else
      _ -> :error
    end
  end

  defp record(_, _, _), do: :error

  defp extra(data, version, offset) do
    with {:ok, mask, tail} <- PSD.section(data, 32),
         {:ok, blending, tail} <- PSD.section(tail, 32),
         <<size, name_tail::binary>> <- tail,
         padding = rem(4 - rem(size + 1, 4), 4),
         <<name::binary-size(size), _::binary-size(padding), additional::binary>> <- name_tail do
      {parsed_tags, warnings} =
        tags(additional, version, offset + byte_size(data) - byte_size(additional), @layer_budget)

      metadata = %{
        pascal_name: :binary.copy(name),
        name: name_from_tags(parsed_tags, name),
        mask: mask(mask),
        blending_ranges: blending_ranges(blending),
        additional_info: parsed_tags
      }

      {metadata, warnings}
    else
      _ -> {%{}, [:truncated_layer_extra_data]}
    end
  end

  defp name_from_tags(tags, fallback) do
    case Enum.find(tags, &(&1.key == "luni" and is_binary(Map.get(&1, :unicode_name)))) do
      nil -> :binary.copy(fallback)
      tag -> tag.unicode_name
    end
  end

  defp mask(<<>>), do: nil

  defp mask(
         <<top::signed-32, left::signed-32, bottom::signed-32, right::signed-32, color, flags,
           rest::binary>>
       ) do
    base = %{
      top: top,
      left: left,
      bottom: bottom,
      right: right,
      default_color: color,
      flags: flags,
      relative_to_layer: (flags &&& 1) != 0,
      disabled: (flags &&& 2) != 0,
      inverted: (flags &&& 4) != 0
    }

    {params, tail} = mask_parameters(flags, rest)
    Map.merge(base, Map.merge(params, real_mask(tail)))
  end

  defp mask(data), do: %{warning: :truncated_mask, length: byte_size(data)}

  defp mask_parameters(flags, <<parameters, rest::binary>>) when (flags &&& 16) != 0 do
    {fields, tail} =
      Enum.reduce(
        [
          {1, :user_density, 1},
          {2, :user_feather_bits, 8},
          {4, :vector_density, 1},
          {8, :vector_feather_bits, 8}
        ],
        {%{parameter_flags: parameters}, rest},
        fn {bit, key, size}, {acc, tail} ->
          case {parameters &&& bit, tail} do
            {0, _} ->
              {acc, tail}

            {_, <<value::unsigned-size(size * 8), remaining::binary>>} ->
              {Map.put(acc, key, value), remaining}

            _ ->
              {Map.put(acc, :warning, :truncated_mask_parameters), <<>>}
          end
        end
      )

    {fields, tail}
  end

  defp mask_parameters(_, rest), do: {%{}, rest}

  defp real_mask(
         <<flags, color, top::signed-32, left::signed-32, bottom::signed-32, right::signed-32,
           _::binary>>
       ) do
    %{
      real_mask: %{
        flags: flags,
        default_color: color,
        top: top,
        left: left,
        bottom: bottom,
        right: right
      }
    }
  end

  defp real_mask(_), do: %{}

  defp global_mask(<<>>), do: nil

  defp global_mask(<<space::16, a::16, b::16, c::16, d::16, opacity::16, kind, _::binary>>),
    do: %{color_space: space, components: {a, b, c, d}, opacity: opacity, kind: kind}

  defp global_mask(data), do: %{length: byte_size(data), warning: :truncated_global_mask}

  defp blending_ranges(data) when byte_size(data) <= 520 do
    for <<source::binary-size(4), destination::binary-size(4) <- data>>,
      do: %{source: :binary.copy(source), destination: :binary.copy(destination)}
  end

  defp blending_ranges(_), do: nil

  defp tags(data, version, offset, budget),
    do: tags(data, version, offset, budget, @tag_limit, [], [])

  defp tags(data, _, _, _, _, acc, warnings) when data in [<<>>, <<0>>, <<0, 0>>, <<0, 0, 0>>],
    do: {Enum.reverse(acc), Enum.uniq(warnings)}

  defp tags(_, _, _, _, 0, acc, warnings),
    do: {Enum.reverse(acc), [:tag_limit_reached | warnings]}

  defp tags(
         <<signature::binary-size(4), key::binary-size(4), rest::binary>>,
         version,
         offset,
         budget,
         limit,
         acc,
         warnings
       )
       when signature in ["8BIM", "8B64"] do
    bits = if signature == "8B64" or (version == 2 and key in @psb_long_keys), do: 64, else: 32

    with <<size::size(bits), tail::binary>> <- rest,
         padding = rem(size, 2),
         <<value::binary-size(size), _::binary-size(padding), remaining::binary>> <- tail do
      header = 8 + div(bits, 8)
      item = %{signature: signature, key: key, offset: offset + header, length: size}
      {record, bytes, next_warnings} = retain_tag(item, value, budget, warnings)
      # Some writers align document-level records to four bytes; skip at most
      # two zero bytes only if followed by a recognized tag signature.
      {remaining, skipped} = skip_padding(remaining)

      tags(
        remaining,
        version,
        offset + header + size + padding + skipped,
        budget - bytes,
        limit - 1,
        [record | acc],
        next_warnings
      )
    else
      _ -> {Enum.reverse(acc), [:truncated_additional_layer_info | warnings]}
    end
  end

  defp tags(_, _, _, _, _, acc, warnings),
    do: {Enum.reverse(acc), [:invalid_additional_layer_signature | warnings]}

  defp skip_padding(<<0, 0, signature::binary-size(4), _::binary>> = data)
       when signature in ["8BIM", "8B64"],
       do: {binary_part(data, 2, byte_size(data) - 2), 2}

  defp skip_padding(data), do: {data, 0}

  defp retain_tag(%{key: key} = item, _, _, warnings) when key in ["Layr", "Lr16", "Lr32"],
    do: {Map.put(item, :data, nil), 0, warnings}

  defp retain_tag(item, value, budget, warnings) when byte_size(value) <= budget do
    {item |> Map.put(:data, :binary.copy(value)) |> Map.merge(decode_tag(item.key, value)),
     byte_size(value), warnings}
  end

  defp retain_tag(item, _, _, warnings),
    do: {Map.put(item, :data, nil), 0, [:tag_data_limit_reached | warnings]}

  defp decode_tag("luni", data) do
    case PSDResources.unicode(data) do
      {:ok, name, _} -> %{unicode_name: name}
      :error -> %{warning: :invalid_unicode_name}
    end
  end

  defp decode_tag("lyid", <<id::32, _::binary>>), do: %{layer_id: id}

  defp decode_tag(key, <<type::32, "8BIM", blend::binary-size(4), _::binary>>)
       when key in ["lsct", "lsdk"],
       do: %{section_type: type, section_blend_mode: blend}

  defp decode_tag(key, <<type::32, _::binary>>) when key in ["lsct", "lsdk"],
    do: %{section_type: type}

  defp decode_tag("iOpa", <<opacity, _::binary>>), do: %{fill_opacity: opacity}
  defp decode_tag("lspf", <<flags::32, _::binary>>), do: %{protection_flags: flags}
  defp decode_tag("lnsr", <<source::binary-size(4), _::binary>>), do: %{name_source: source}
  defp decode_tag("clbl", <<value, _::binary>>), do: %{blend_clipped: value != 0}
  defp decode_tag("infx", <<value, _::binary>>), do: %{blend_interior: value != 0}
  defp decode_tag("knko", <<value, _::binary>>), do: %{knockout: value != 0}
  defp decode_tag(_, _), do: %{}

  defp channel_data(layers, data, offset) do
    {updated, _, _, warnings} =
      Enum.reduce(layers, {[], data, offset, []}, fn layer, {acc, tail, pos, warnings} ->
        {channels, tail, pos, warnings} = channels(layer.channels, tail, pos, warnings)
        {[Map.put(layer, :channels, channels) | acc], tail, pos, warnings}
      end)

    {Enum.reverse(updated), Enum.uniq(warnings)}
  end

  defp channels(channels, data, offset, warnings) do
    {records, rest, pos, warnings} =
      Enum.reduce(channels, {[], data, offset, warnings}, fn channel,
                                                             {acc, tail, pos, warnings} ->
        size = channel.length

        case tail do
          <<value::binary-size(size), remaining::binary>> ->
            entry = channel_entry(channel, value, pos)

            {[entry | acc], remaining, pos + size, warnings}

          _ ->
            {[Map.put(channel, :truncated, true) | acc], <<>>, pos,
             [:truncated_layer_channel_data | warnings]}
        end
      end)

    {Enum.reverse(records), rest, pos, warnings}
  end

  defp channel_entry(channel, <<code::16, _::binary>>, pos) do
    Map.merge(channel, %{offset: pos, compression_code: code, compression: PSD.compression(code)})
  end

  defp channel_entry(channel, _, pos), do: Map.put(channel, :offset, pos)
end
