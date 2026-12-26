defmodule FormatParser.Image.PSDResources do
  @moduledoc false
  alias FormatParser.Metadata.{Exif, ICC, IPTC}
  @max_bytes 16 * 1024 * 1024
  @limit 4096
  @doc false
  @spec parse(binary(), non_neg_integer()) :: map()
  def parse(data, offset), do: read(data, offset, [], @max_bytes, @limit, [])

  @doc false
  @spec unicode(binary()) :: {:ok, binary(), binary()} | :error
  def unicode(<<count::32, rest::binary>>) when count <= 32_768 do
    size = count * 2

    with <<value::binary-size(size), tail::binary>> <- rest,
         decoded when is_binary(decoded) <-
           :unicode.characters_to_binary(value, {:utf16, :big}, :utf8) do
      {:ok, String.trim_trailing(decoded, <<0>>), tail}
    else
      _ -> :error
    end
  end

  def unicode(_), do: :error

  defp read(<<>>, _, acc, _, _, warnings), do: finish(acc, warnings)
  defp read(_, _, acc, _, 0, warnings), do: finish(acc, [:resource_limit_reached | warnings])

  defp read(<<"8BIM", id::16, name_size, rest::binary>>, offset, acc, budget, limit, warnings) do
    name_pad = rem(name_size + 1, 2)

    with <<name::binary-size(name_size), _::binary-size(name_pad), size::32, tail::binary>> <-
           rest,
         padding = rem(size, 2),
         <<value::binary-size(size), _::binary-size(padding), remaining::binary>> <- tail do
      header_size = 11 + name_size + name_pad
      item = %{id: id, name: :binary.copy(name), offset: offset + header_size, length: size}
      {record, bytes, next_warnings} = retain(item, value, budget, warnings)

      read(
        remaining,
        offset + header_size + size + padding,
        [record | acc],
        budget - bytes,
        limit - 1,
        next_warnings
      )
    else
      _ -> finish(acc, [:truncated_resource | warnings])
    end
  end

  defp read(_, _, acc, _, _, warnings), do: finish(acc, [:invalid_resource_signature | warnings])

  defp retain(item, data, budget, warnings) when byte_size(data) <= budget do
    record = item |> Map.put(:data, :binary.copy(data)) |> Map.merge(decode(item.id, data))
    {record, byte_size(data), warnings}
  end

  defp retain(item, _, _, warnings),
    do: {Map.put(item, :data, nil), 0, [:resource_data_limit_reached | warnings]}

  defp finish(acc, warnings),
    do: %{resources: Enum.reverse(acc), warnings: warnings |> Enum.uniq() |> Enum.reverse()}

  defp decode(
         1005,
         <<x::32, x_unit::16, width_unit::16, y::32, y_unit::16, height_unit::16, _::binary>>
       ) do
    %{
      kind: :resolution,
      resolution: %{
        horizontal: x / 65_536,
        vertical: y / 65_536,
        horizontal_unit: x_unit,
        vertical_unit: y_unit,
        width_unit: width_unit,
        height_unit: height_unit
      }
    }
  end

  defp decode(1006, data), do: %{kind: :alpha_names, alpha_names: pascal_names(data, [], 4096)}

  defp decode(1008, <<size, value::binary-size(size), _::binary>>),
    do: %{kind: :caption, caption: :binary.copy(value)}

  defp decode(1010, <<space::16, a::16, b::16, c::16, d::16, _::binary>>),
    do: %{kind: :background_color, color_space: space, components: {a, b, c, d}}

  defp decode(1028, data), do: %{kind: :iptc, iptc: IPTC.datasets(data)}

  defp decode(1032, <<version::32, h::32, v::32, count::32, rest::binary>>)
       when count <= 4096 and byte_size(rest) >= count * 5 do
    <<records::binary-size(count * 5), _::binary>> = rest

    guides =
      for <<location::32, direction <- records>>,
        do: %{location_32nd_px: location, direction: direction}

    %{
      kind: :grid_and_guides,
      grid_version: version,
      horizontal_grid: h,
      vertical_grid: v,
      guides: guides
    }
  end

  defp decode(
         id,
         <<code::32, width::32, height::32, row::32, total::32, compressed::32, bpp::16,
           planes::16, image::binary>>
       )
       when id in [1033, 1036] do
    %{
      kind: :thumbnail,
      thumbnail: %{
        format_code: code,
        width_px: width,
        height_px: height,
        row_bytes: row,
        total_size: total,
        compressed_size: compressed,
        bits_per_pixel: bpp,
        planes: planes,
        color_order: if(id == 1033, do: :bgr, else: :rgb),
        data_length: byte_size(image),
        size_matches: compressed == byte_size(image)
      }
    }
  end

  defp decode(1034, <<flag, _::binary>>), do: %{kind: :copyright, copyrighted: flag != 0}
  defp decode(1035, data), do: %{kind: :url, url: :binary.copy(data)}
  defp decode(1039, data), do: %{kind: :icc_profile, icc_metadata: ICC.parse(data)}
  defp decode(1041, <<flag, _::binary>>), do: %{kind: :untagged_profile, untagged: flag != 0}

  defp decode(1045, data),
    do: %{kind: :unicode_alpha_names, alpha_names: unicode_names(data, [], 4096)}

  defp decode(1046, <<value::16, _::binary>>), do: %{kind: :indexed_color_count, value: value}
  defp decode(1047, <<value::16, _::binary>>), do: %{kind: :transparency_index, value: value}

  defp decode(1057, <<version::32, merged, rest::binary>>) do
    with {:ok, writer, tail} <- unicode(rest),
         {:ok, reader, tail} <- unicode(tail),
         <<file_version::32, _::binary>> <- tail do
      %{
        kind: :version_info,
        version: version,
        has_real_merged_data: merged != 0,
        writer: writer,
        reader: reader,
        file_version: file_version
      }
    else
      _ -> %{kind: :version_info, warning: :invalid_version_info}
    end
  end

  defp decode(id, data) when id in [1058, 1059] do
    tiff =
      case data do
        <<"Exif", 0, 0, tail::binary>> -> tail
        _ -> data
      end

    %{kind: :exif, exif_metadata: Exif.parse(tiff)}
  end

  defp decode(1060, _), do: %{kind: :xmp}
  defp decode(1061, _), do: %{kind: :caption_digest}
  defp decode(1037, <<angle::32, _::binary>>), do: %{kind: :global_angle, angle: angle}
  defp decode(1044, <<seed::32, _::binary>>), do: %{kind: :layer_id_seed, seed: seed}

  defp decode(1049, <<altitude::32, _::binary>>),
    do: %{kind: :global_altitude, altitude: altitude}

  defp decode(1024, <<index::16, _::binary>>), do: %{kind: :target_layer, index: index}

  defp decode(1064, <<version::32, ratio::float-64, _::binary>>),
    do: %{kind: :pixel_aspect_ratio, version: version, ratio: ratio}

  defp decode(1064, _), do: %{kind: :pixel_aspect_ratio}
  defp decode(id, _) when id in 2000..2997, do: %{kind: :path}
  defp decode(_, _), do: %{}

  defp pascal_names(<<size, name::binary-size(size), rest::binary>>, acc, limit) when limit > 0,
    do: pascal_names(rest, [:binary.copy(name) | acc], limit - 1)

  defp pascal_names(_, acc, _), do: Enum.reverse(acc)

  defp unicode_names(data, acc, limit) when limit > 0 do
    case unicode(data) do
      {:ok, name, rest} -> unicode_names(rest, [name | acc], limit - 1)
      :error -> Enum.reverse(acc)
    end
  end

  defp unicode_names(_, acc, _), do: Enum.reverse(acc)
end
