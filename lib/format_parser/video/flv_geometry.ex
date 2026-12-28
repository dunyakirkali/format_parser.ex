defmodule FormatParser.Video.FLVGeometry do
  @moduledoc """
  Bounded AVC/HEVC sequence parameter set geometry. Reads only the syntax
  preceding crop/conformance-window fields (ITU-T H.264 and H.265); no
  slice decoding, reference resolution or VUI interpretation.
  """
  import Bitwise

  @doc "Reads coded and cropped dimensions from the first AVC or HEVC SPS in a configuration record."
  @spec dimensions(:avc | :hevc, binary()) :: map() | nil
  def dimensions(:avc, <<_::40, _::3, count::5, size::16, data::binary>>)
      when count > 0 and size <= min(byte_size(data), 65_536) do
    case binary_part(data, 0, size) do
      <<_::1, _::2, 7::5, sps::binary>> -> avc(rbsp(sps))
      _ -> nil
    end
  end

  def dimensions(:hevc, <<_::binary-size(22), count, data::binary>>) do
    case find_hevc_sps(data, min(count, 64)) do
      <<_::1, 33::6, _::9, sps::binary>> -> hevc(rbsp(sps))
      _ -> nil
    end
  end

  def dimensions(_, _), do: nil

  defp avc(<<profile, _::16, data::bitstring>>) do
    with {_, rest} <- ue(data),
         {chroma, rest} <- avc_chroma(profile, rest),
         {_, rest} <- ue(rest),
         {rest, _} <- avc_order(rest),
         {_, rest} <- ue(rest),
         <<_::1, rest::bitstring>> <- rest,
         {[w, h], rest} <- many(rest, 2),
         <<frame::1, rest::bitstring>> <- rest,
         rest when is_bitstring(rest) <- skip(rest, if(frame == 0, do: 1, else: 0)),
         <<_::1, crop::1, rest::bitstring>> <- rest,
         offsets when is_list(offsets) <- crop_offsets(crop, rest) do
      geometry((w + 1) * 16, (h + 1) * 16 * (2 - frame), chroma, 2 - frame, offsets)
    else
      _ -> nil
    end
  end

  defp avc(_), do: nil

  @high_profiles [44, 83, 86, 100, 110, 118, 122, 128, 134, 135, 138, 139, 244]
  defp avc_chroma(profile, data) when profile in @high_profiles do
    with {chroma, rest} when chroma in 0..3 <- ue(data),
         {separate, rest} <- chroma_plane(chroma, rest),
         {_, rest} <- ue(rest),
         {_, rest} <- ue(rest),
         <<_::1, scaling::1, rest::bitstring>> <- rest,
         tail when is_bitstring(tail) <-
           scaling_lists(rest, scaling, if(chroma == 3, do: 12, else: 8), 0) do
      {if(separate == 1, do: 0, else: chroma), tail}
    else
      _ -> nil
    end
  end

  defp avc_chroma(_, data), do: {1, data}

  defp chroma_plane(3, <<separate::1, rest::bitstring>>), do: {separate, rest}
  defp chroma_plane(3, _), do: nil
  defp chroma_plane(_, rest), do: {0, rest}

  defp scaling_lists(data, 0, _, _), do: data
  defp scaling_lists(data, _, count, count), do: data

  defp scaling_lists(<<0::1, rest::bitstring>>, 1, count, index),
    do: scaling_lists(rest, 1, count, index + 1)

  defp scaling_lists(<<1::1, rest::bitstring>>, 1, count, index) do
    case scaling_list(rest, if(index < 6, do: 16, else: 64), 8) do
      tail when is_bitstring(tail) -> scaling_lists(tail, 1, count, index + 1)
      _ -> nil
    end
  end

  defp scaling_lists(_, _, _, _), do: nil
  defp scaling_list(data, 0, _), do: data
  defp scaling_list(data, _, 0), do: data

  defp scaling_list(data, count, last) do
    case ue(data) do
      {code, rest} ->
        delta = if rem(code, 2) == 0, do: -div(code, 2), else: div(code + 1, 2)
        scaling_list(rest, count - 1, last + delta &&& 255)

      _ ->
        nil
    end
  end

  defp avc_order(data) do
    case ue(data) do
      {0, rest} ->
        case ue(rest) do
          {_, tail} -> {tail, 0}
          _ -> nil
        end

      {1, <<_::1, rest::bitstring>>} ->
        with {_, rest} <- many(rest, 2),
             {count, rest} when count <= 256 <- ue(rest),
             {_, tail} <- many(rest, count),
             do: {tail, 1}

      {2, rest} ->
        {rest, 2}

      _ ->
        nil
    end
  end

  defp find_hevc_sps(_, 0), do: nil

  defp find_hevc_sps(<<_::2, 33::6, count::16, size::16, data::binary>>, _)
       when count > 0 and size <= byte_size(data),
       do: binary_part(data, 0, size)

  defp find_hevc_sps(<<_::8, count::16, data::binary>>, left) when count <= 4096 do
    case skip_units(data, count) do
      rest when is_binary(rest) -> find_hevc_sps(rest, left - 1)
      _ -> nil
    end
  end

  defp find_hevc_sps(_, _), do: nil
  defp skip_units(data, 0), do: data

  defp skip_units(<<size::16, data::binary-size(size), rest::binary>>, count) do
    _ = data
    skip_units(rest, count - 1)
  end

  defp skip_units(_, _), do: nil

  defp hevc(<<_::4, layers::3, _::1, _::96, data::bitstring>>) when layers <= 6 do
    with rest when is_bitstring(rest) <- profile_tier_level(data, layers),
         {_, rest} <- ue(rest),
         {chroma, rest} when chroma in 0..3 <- ue(rest),
         {separate, rest} <- chroma_plane(chroma, rest),
         {[w, h], <<crop::1, rest::bitstring>>} <- many(rest, 2),
         offsets when is_list(offsets) <- crop_offsets(crop, rest) do
      geometry(w, h, if(separate == 1, do: 0, else: chroma), 1, offsets)
    else
      _ -> nil
    end
  end

  defp hevc(_), do: nil

  defp profile_tier_level(data, 0), do: data

  defp profile_tier_level(data, layers) do
    flag_size = layers * 2
    reserved_size = (8 - layers) * 2

    case data do
      <<flags::bitstring-size(^flag_size), _::size(^reserved_size), rest::bitstring>> ->
        bits = Enum.sum(for <<profile::1, level::1 <- flags>>, do: profile * 88 + level * 8)
        skip(rest, bits)

      _ ->
        nil
    end
  end

  defp crop_offsets(0, _), do: [0, 0, 0, 0]

  defp crop_offsets(1, data) do
    case many(data, 4) do
      {offsets, _} -> offsets
      _ -> nil
    end
  end

  defp geometry(w, h, chroma, field, [left, right, top, bottom]) do
    x = if chroma in [1, 2], do: 2, else: 1
    y = if chroma == 1, do: 2 * field, else: field
    width = w - (left + right) * x
    height = h - (top + bottom) * y

    if width > 0 and height > 0 and w <= 0xFFFFFFFF and h <= 0xFFFFFFFF do
      %{
        coded_width_px: w,
        coded_height_px: h,
        width_px: width,
        height_px: height,
        crop_left_px: left * x,
        crop_right_px: right * x,
        crop_top_px: top * y,
        crop_bottom_px: bottom * y
      }
    end
  end

  defp rbsp(data), do: :binary.replace(data, <<0, 0, 3>>, <<0, 0>>, [:global])

  defp skip(data, count) when bit_size(data) >= count do
    <<_::size(^count), rest::bitstring>> = data
    rest
  end

  defp skip(_, _), do: nil
  defp many(data, count), do: many(data, count, [])
  defp many(data, 0, acc), do: {Enum.reverse(acc), data}

  defp many(data, count, acc) do
    case ue(data) do
      {value, rest} -> many(rest, count - 1, [value | acc])
      _ -> nil
    end
  end

  defp ue(data), do: ue(data, 0)
  defp ue(<<0::1, rest::bitstring>>, zeros) when zeros < 31, do: ue(rest, zeros + 1)

  defp ue(<<1::1, rest::bitstring>>, zeros) when bit_size(rest) >= zeros do
    <<value::size(^zeros), tail::bitstring>> = rest
    {(1 <<< zeros) - 1 + value, tail}
  end

  defp ue(_, _), do: nil
end
