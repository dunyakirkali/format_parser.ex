defmodule FormatParser.Video.BMFFCodec do
  @moduledoc """
  Visual sample-description headers and bounded ISO BMFF/QuickTime decoder,
  color, aperture and display configuration records. No media sample decoding.
  """
  alias FormatParser.Audio.M4ABoxes, as: Boxes
  alias FormatParser.Image.HEIFProperties

  @shared ~w(hvcC av1C colr clap pasp mdcv clli)
  @config_limit 64
  @entry_limit 32

  @doc "Reads video sample descriptions and their configuration boxes."
  @spec descriptions(map() | nil) :: [map()]
  def descriptions(nil), do: []
  def descriptions(box), do: box.children |> Enum.take(@entry_limit) |> Enum.map(&description/1)

  defp description(
         %{
           type: type,
           data:
             <<_::48, reference::16, version::16, revision::16, vendor::32, temporal::32,
               spatial::32, width::16, height::16, hres::32, vres::32, reserved::32, frames::16,
               name::binary-size(32), depth::16, table::signed-16, tail::binary>>
         } = box
       ) do
    %{
      codec: :binary.copy(type),
      offset: box.offset,
      data_reference_index: reference,
      version: version,
      revision: revision,
      vendor: vendor,
      temporal_quality: temporal,
      spatial_quality: spatial,
      width_px: positive(width),
      height_px: positive(height),
      horizontal_resolution: hres / 65_536,
      vertical_resolution: vres / 65_536,
      reserved: reserved,
      frame_count: frames,
      compressor_name: compressor_name(name),
      compressor_name_raw: :binary.copy(name),
      depth: depth,
      color_table_id: table,
      configuration: configurations(box.children),
      unparsed_extension: if(box.children == [] and tail != <<>>, do: Boxes.raw(tail))
    }
  end

  defp description(box), do: %{codec: box.type, offset: box.offset, raw: Boxes.raw(box.data)}
  defp positive(0), do: nil
  defp positive(n), do: n

  defp compressor_name(<<size, rest::binary>>) when size <= 31,
    do: :binary.copy(binary_part(rest, 0, size))

  defp compressor_name(_), do: nil

  defp configurations(children) do
    {entries, _} = children |> Enum.take(@config_limit) |> Enum.map_reduce(256 * 1024, &config/2)
    entries
  end

  defp config(box, budget) do
    base = %{type: box.type, offset: box.offset, length: box.data_length}

    if box.data_length <= min(budget, 65_536) do
      raw = :binary.copy(box.data)
      value = interpret(box)
      {Map.merge(base, %{raw: raw, value: value}), budget - byte_size(raw)}
    else
      {Map.put(base, :warning, :configuration_metadata_limit), budget}
    end
  end

  @doc "Decodes a bounded decoder configuration record shared by ISO BMFF and FLV."
  @spec decoder_configuration(binary(), binary()) :: map() | nil
  def decoder_configuration(type, data)
      when type in ["avcC", "hvcC", "av1C", "vpcC"] and byte_size(data) <= 65_536 do
    interpret(%{type: type, data: data, offset: 0, data_length: byte_size(data)})
  end

  def decoder_configuration(_, _), do: nil

  defp interpret(%{type: type} = box) when type in @shared do
    [result] = HEIFProperties.parse([box], 65_536)
    value = result[:value] || %{warning: :invalid_configuration}

    case {type, value} do
      {"hvcC", %{array_count: count, configuration_arrays_raw: raw}} ->
        Map.merge(value, hevc_arrays(raw, count, []))

      _ ->
        value
    end
  end

  defp interpret(%{
         type: "avcC",
         data:
           <<version, profile, compat, level, _::6, nal_length::2, _::3, sps_count::5,
             rest::binary>>
       }) do
    base = %{
      version: version,
      profile: profile,
      compatibility: compat,
      level: level,
      nal_length_size: nal_length + 1,
      sps_count: sps_count
    }

    with {:ok, sps, <<pps_count, tail::binary>>} <- nal_units(rest, sps_count, []),
         {:ok, pps, remainder} <- nal_units(tail, pps_count, []) do
      Map.merge(base, %{
        sps: sps,
        pps_count: pps_count,
        pps: pps,
        complete: true,
        extension: avc_extension(profile, remainder)
      })
    else
      _ -> Map.put(base, :complete, false)
    end
  end

  defp interpret(%{
         type: "vpcC",
         data:
           <<version, flags::24, profile, level, depth::4, chroma::3, full::1, p, t, m, size::16,
             rest::binary>>
       }) do
    %{
      version: version,
      flags: flags,
      profile: profile,
      level: level,
      bit_depth: depth,
      chroma_subsampling: chroma,
      full_range: full == 1,
      color_primaries: p,
      transfer_characteristics: t,
      matrix_coefficients: m,
      initialization_size: size,
      initialization_complete: size <= byte_size(rest),
      initialization: Boxes.raw(rest)
    }
  end

  defp interpret(%{type: "fiel", data: <<fields, detail, _::binary>>}),
    do: %{field_count: fields, field_detail: detail}

  defp interpret(%{type: "btrt", data: <<buffer::32, max::32, avg::32, _::binary>>}),
    do: %{buffer_size: buffer, max_bitrate_bps: max, average_bitrate_bps: avg}

  defp interpret(%{type: "gama", data: <<gamma::32, _::binary>>}), do: %{gamma: gamma / 65_536}

  defp interpret(%{type: "esds", data: <<version, flags::24, rest::binary>>}),
    do: %{version: version, flags: flags, descriptor_bytes: Boxes.raw(rest)}

  defp interpret(%{type: "sinf"} = box) do
    %{
      original_format: Boxes.raw(Boxes.data(Boxes.child(box, "frma"))),
      scheme: scheme(Boxes.data(Boxes.child(box, "schm"))),
      track_encryption: box.children |> Boxes.descendants("tenc") |> Enum.map(&Boxes.raw(&1.data))
    }
  end

  defp interpret(box), do: Boxes.raw(box.data)

  defp scheme(<<version, flags::24, type::binary-size(4), scheme_version::32, rest::binary>>),
    do: %{
      version: version,
      flags: flags,
      type: :binary.copy(type),
      scheme_version: scheme_version,
      uri_bytes: Boxes.raw(rest)
    }

  defp scheme(_), do: nil

  defp nal_units(data, 0, acc), do: {:ok, Enum.reverse(acc), data}

  defp nal_units(<<size::16, rest::binary>>, count, acc)
       when count <= 4096 and size <= byte_size(rest) do
    <<unit::binary-size(size), tail::binary>> = rest

    nal_units(tail, count - 1, [
      %{length: size, first_byte: if(size > 0, do: :binary.first(unit))} | acc
    ])
  end

  defp nal_units(_, _, _), do: :error

  defp hevc_arrays(data, 0, acc), do: %{arrays: Enum.reverse(acc), arrays_complete: data == <<>>}

  defp hevc_arrays(<<complete::1, _::1, type::6, count::16, rest::binary>>, left, acc)
       when left > 0 do
    case nal_units(rest, count, []) do
      {:ok, units, tail} ->
        hevc_arrays(tail, left - 1, [
          %{
            array_completeness: complete == 1,
            nal_unit_type: type,
            nal_count: count,
            units: units
          }
          | acc
        ])

      _ ->
        %{arrays: Enum.reverse(acc), arrays_complete: false}
    end
  end

  defp hevc_arrays(_, _, acc), do: %{arrays: Enum.reverse(acc), arrays_complete: false}

  defp avc_extension(
         profile,
         <<_::6, chroma::2, _::5, luma::3, _::5, chroma_depth::3, count, rest::binary>>
       )
       when profile in [100, 110, 122, 144, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135] do
    base = %{
      chroma_format: chroma,
      bit_depth_luma: luma + 8,
      bit_depth_chroma: chroma_depth + 8,
      sps_extension_count: count
    }

    case nal_units(rest, count, []) do
      {:ok, units, remaining} ->
        Map.merge(base, %{sps_extensions: units, remaining: Boxes.raw(remaining)})

      _ ->
        Map.put(base, :complete, false)
    end
  end

  defp avc_extension(_, <<>>), do: nil
  defp avc_extension(_, rest), do: Boxes.raw(rest)
end
