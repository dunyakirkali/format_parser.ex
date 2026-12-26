defmodule FormatParser.Image.HEIFProperties do
  @moduledoc false

  alias FormatParser.Metadata.ICC

  @max_raw 65_536
  @max_icc 4 * 1024 * 1024
  @budget 8 * 1024 * 1024

  @doc "Decodes the ordered property inventory; indexes are one-based."
  @spec parse([map()], non_neg_integer()) :: [map()]
  def parse(boxes, budget \\ @budget) do
    {properties, _} =
      boxes |> Enum.with_index(1) |> Enum.map_reduce(budget, &property/2)

    properties
  end

  defp property({box, index}, budget) do
    limit = if box.type == "colr", do: @max_icc, else: @max_raw

    base = %{index: index, type: box.type, offset: box.offset, length: box.data_length}

    if box.data_length <= min(limit, budget) do
      raw = :binary.copy(box.data)
      {Map.merge(base, %{raw: raw, value: decode(box.type, raw)}), budget - byte_size(raw)}
    else
      {Map.put(base, :warning, :property_metadata_limit), budget}
    end
  end

  defp decode("ispe", <<0, _::24, w::32, h::32>>), do: %{width_px: w, height_px: h}

  defp decode("pixi", <<0, _::24, count, bits::binary-size(count)>>),
    do: %{channel_count: count, bits_per_channel: :binary.bin_to_list(bits)}

  defp decode("colr", <<"nclx", p::16, t::16, m::16, full::1, reserved::7>>),
    do: %{
      color_type: "nclx",
      color_primaries: p,
      transfer_characteristics: t,
      matrix_coefficients: m,
      full_range: full == 1,
      reserved: reserved
    }

  defp decode("colr", <<"nclc", p::16, t::16, m::16>>),
    do: %{
      color_type: "nclc",
      color_primaries: p,
      transfer_characteristics: t,
      matrix_coefficients: m
    }

  defp decode("colr", <<type::binary-size(4), profile::binary>>) when type in ["prof", "rICC"],
    do: %{color_type: type, icc_profile: profile, icc_metadata: ICC.parse(profile)}

  defp decode("irot", <<reserved::6, angle::2>>),
    do: %{rotation_degrees_ccw: angle * 90, reserved: reserved}

  defp decode("imir", <<reserved::7, axis::1>>),
    do: %{axis: axis, reserved: reserved}

  defp decode(
         "clap",
         <<wn::32, wd::32, hn::32, hd::32, xn::signed-32, xd::32, yn::signed-32, yd::32>>
       ),
       do: %{
         width: {wn, wd},
         height: {hn, hd},
         horizontal_offset: {xn, xd},
         vertical_offset: {yn, yd}
       }

  defp decode("pasp", <<h::32, v::32>>), do: %{horizontal_spacing: h, vertical_spacing: v}

  defp decode("rloc", <<0, flags::24, x::32, y::32>>),
    do: %{flags: flags, horizontal_offset: x, vertical_offset: y}

  defp decode("auxC", <<0, _::24, rest::binary>>) do
    case :binary.split(rest, <<0>>) do
      [type, subtype] -> %{auxiliary_type: type, subtype: subtype}
      _ -> %{warning: :invalid_auxiliary_type}
    end
  end

  defp decode(
         "av1C",
         <<marker::1, version::7, profile::3, level::5, tier::1, high::1, twelve::1, mono::1,
           subx::1, suby::1, sample::2, reserved::3, delay_flag::1, delay::4, config::binary>>
       ),
       do: %{
         marker: marker,
         version: version,
         profile: profile,
         level: level,
         tier: tier,
         high_bitdepth: high == 1,
         twelve_bit: twelve == 1,
         monochrome: mono == 1,
         chroma_subsampling_x: subx,
         chroma_subsampling_y: suby,
         chroma_sample_position: sample,
         reserved: reserved,
         initial_presentation_delay: if(delay_flag == 1, do: delay + 1),
         config_obus: config
       }

  defp decode(
         "hvcC",
         <<version, space::2, tier::1, profile::5, compatibility::32, constraints::48, level,
           _::4, spatial::12, _::6, parallel::2, _::6, chroma::2, _::5, luma::3, _::5,
           chroma_depth::3, avg_rate::16, constant::2, temporal::3, nested::1, length_size::2,
           arrays, rest::binary>>
       ),
       do: %{
         version: version,
         profile_space: space,
         tier: tier,
         profile: profile,
         compatibility_flags: compatibility,
         constraint_flags: constraints,
         level: level,
         min_spatial_segmentation_idc: spatial,
         parallelism_type: parallel,
         chroma_format: chroma,
         bit_depth_luma: luma + 8,
         bit_depth_chroma: chroma_depth + 8,
         average_frame_rate: avg_rate,
         constant_frame_rate: constant,
         temporal_layers: temporal,
         temporal_id_nested: nested == 1,
         nal_length_size: length_size + 1,
         array_count: arrays,
         configuration_arrays_raw: rest
       }

  defp decode("clli", <<max::16, average::16>>),
    do: %{max_content_light_level: max, max_frame_average_light_level: average}

  defp decode(
         "mdcv",
         <<rx::16, ry::16, gx::16, gy::16, bx::16, by::16, wx::16, wy::16, max::32, min::32>>
       ),
       do: %{
         display_primaries: [{rx, ry}, {gx, gy}, {bx, by}],
         white_point: {wx, wy},
         max_luminance: max,
         min_luminance: min
       }

  defp decode("lsel", <<layer::16>>), do: %{layer_id: layer}

  defp decode("a1lx", <<reserved::7, large::1, rest::binary>>) do
    width = if large == 1, do: 32, else: 16

    case rest do
      <<a::size(width), b::size(width), c::size(width)>> ->
        %{reserved: reserved, large_size: large == 1, layer_sizes: [a, b, c]}

      _ ->
        %{warning: :invalid_layer_sizes}
    end
  end

  defp decode(_, _), do: nil
end
