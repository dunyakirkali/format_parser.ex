defmodule FormatParser.Image.JBIG2Segment do
  @moduledoc false
  import Bitwise
  import FormatParser.Image.JBIG2Header, only: [bit?: 2]

  @region_types [4, 6, 7, 20, 22, 23, 36, 38, 39, 40, 42, 43]
  @max_extension 64 * 1024
  @max_profiles 1024

  @doc "Reports whether the segment type describes a bitmap region."
  @spec region?(integer()) :: boolean()
  def region?(type), do: type in @region_types

  @doc "Extracts metadata from a bounded segment body, without decoding pixels."
  @spec decode(map(), binary(), non_neg_integer()) ::
          {map(), non_neg_integer(), [term()]}
  def decode(%{type: 48} = segment, data, budget) do
    result = page(data)
    decoded(segment, result, budget)
  end

  def decode(%{type: 50} = segment, <<row::32>>, budget),
    do: {Map.put(segment, :end_row, row), budget, []}

  def decode(%{type: 50} = segment, _, budget),
    do: {segment, budget, [:invalid_stripe_length]}

  def decode(%{type: type} = segment, data, budget) when type in [49, 51] do
    warnings = if data == <<>>, do: [], else: [:invalid_end_segment_length]
    {segment, budget, warnings}
  end

  def decode(%{type: 52} = segment, data, budget) do
    if byte_size(data) <= budget do
      decoded(segment, profiles(data), budget - byte_size(data))
    else
      {segment, budget, [:profile_metadata_limit]}
    end
  end

  def decode(%{type: 62} = segment, <<type::32, data::binary>>, budget) do
    extension = %{
      type: type,
      reserved: bit?(type, 29),
      dependent: bit?(type, 30),
      necessary: bit?(type, 31)
    }

    if byte_size(data) <= min(budget, @max_extension) do
      blob = :binary.copy(data)
      {details, warnings} = extension_details(type, blob)
      extension = Map.merge(extension, Map.put(details, :data, blob))
      {Map.put(segment, :extension, extension), budget - byte_size(data), warnings}
    else
      {Map.put(segment, :extension, extension), budget, [:extension_metadata_limit]}
    end
  end

  def decode(%{type: 62} = segment, _, budget),
    do: {segment, budget, [:truncated_extension_type]}

  def decode(%{type: type} = segment, data, budget) when type in @region_types,
    do: decoded(segment, region(data), budget)

  def decode(%{type: 54} = segment, data, budget),
    do: decoded(segment, colour_palette(data), budget)

  def decode(segment, _, budget), do: {segment, budget, []}

  defp decoded(segment, {:ok, key, value, warnings}, budget),
    do: {Map.put(segment, key, value), budget, warnings}

  defp decoded(segment, {:error, reason}, budget), do: {segment, budget, [reason]}

  defp page(<<w::32, h::32, xres::32, yres::32, flags, stripes::16>>) do
    striped = bit?(stripes, 15)

    page = %{
      width_px: nonzero(w),
      height_px: if(h == 0xFFFFFFFF, do: nil, else: nonzero(h)),
      declared_height_px: if(h == 0xFFFFFFFF, do: nil, else: h),
      height_unknown: h == 0xFFFFFFFF,
      x_resolution_px_per_metre: nonzero(xres),
      y_resolution_px_per_metre: nonzero(yres),
      flags: flags,
      eventually_lossless: bit?(flags, 0),
      may_contain_refinements: bit?(flags, 1),
      default_pixel_value: flags >>> 2 &&& 1,
      default_combination_operator: operator(flags >>> 3 &&& 3),
      requires_auxiliary_buffers: bit?(flags, 5),
      combination_operator_overridden: bit?(flags, 6),
      may_contain_colour: bit?(flags, 7),
      stripe_flags: stripes,
      striped: striped,
      maximum_stripe_size: stripes &&& 0x7FFF
    }

    {:ok, :page_information, page, page_warnings(page)}
  end

  defp page(_), do: {:error, :invalid_page_information_length}

  defp page_warnings(page) do
    Enum.flat_map(
      [
        {is_nil(page.width_px) or page.declared_height_px == 0, :invalid_page_dimensions},
        {page.height_unknown and not page.striped, :unknown_height_without_stripes},
        {page.striped and page.maximum_stripe_size == 0, :invalid_maximum_stripe_size}
      ],
      fn {invalid, reason} -> if invalid, do: [reason], else: [] end
    )
  end

  defp nonzero(0), do: nil
  defp nonzero(value), do: value

  defp operator(0), do: :or
  defp operator(1), do: :and
  defp operator(2), do: :xor
  defp operator(3), do: :xnor
  defp operator(4), do: :replace
  defp operator(_), do: :unknown

  defp profiles(<<count::32, rest::binary>>)
       when count <= @max_profiles and byte_size(rest) == count * 4,
       do: {:ok, :profile_ids, for(<<id::32 <- rest>>, do: id), []}

  defp profiles(_), do: {:error, :invalid_or_excessive_profiles}

  defp region(<<w::32, h::32, x::32, y::32, flags, _::binary>>) do
    {:ok, :region,
     %{
       width_px: w,
       height_px: h,
       x_offset: x,
       y_offset: y,
       flags: flags,
       combination_operator: operator(flags &&& 7),
       colour_extension: bit?(flags, 3)
     }, []}
  end

  defp region(_), do: {:error, :truncated_region_information}

  defp colour_palette(<<flags, rest::binary>>) do
    case palette_flags(flags, rest, [flags], 1) do
      {:ok, all_flags, <<components, length, values::32, _::binary>>} ->
        {:ok, :colour_palette,
         %{
           flags: all_flags,
           colour_space: flags >>> 1 &&& 15,
           component_count: components,
           component_length: length,
           value_count: values
         }, []}

      _ ->
        {:error, :truncated_or_excessive_palette_header}
    end
  end

  defp colour_palette(_), do: {:error, :truncated_or_excessive_palette_header}

  defp palette_flags(flags, rest, acc, count) when count < 16 do
    case {bit?(flags, 0), rest} do
      {false, _} -> {:ok, Enum.reverse(acc), rest}
      {true, <<next, tail::binary>>} -> palette_flags(next, tail, [next | acc], count + 1)
      _ -> :error
    end
  end

  defp palette_flags(_, _, _, _), do: :error

  defp extension_details(type, blob) when type in [0x20000000, 0x20000002] do
    width = if type == 0x20000000, do: 1, else: 2
    encoding = if width == 1, do: :latin1, else: :ucs2_be

    case comments(blob, width, []) do
      {:ok, pairs} -> {%{encoding: encoding, comments: pairs}, []}
      :error -> {%{encoding: encoding}, [:invalid_comment_extension]}
    end
  end

  defp extension_details(_, _), do: {%{}, []}

  defp comments(data, width, acc) do
    case read_string(data, width) do
      {:ok, <<>>, <<>>} ->
        {:ok, Enum.reverse(acc)}

      {:ok, name, rest} when name != <<>> ->
        case read_string(rest, width) do
          {:ok, value, tail} -> comments(tail, width, [%{name: name, value: value} | acc])
          :error -> :error
        end

      _ ->
        :error
    end
  end

  defp read_string(data, width), do: read_string(data, data, width, 0)

  defp read_string(<<0, rest::binary>>, original, 1, size),
    do: {:ok, binary_part(original, 0, size), rest}

  defp read_string(<<0, 0, rest::binary>>, original, 2, size),
    do: {:ok, binary_part(original, 0, size), rest}

  defp read_string(data, original, width, size) do
    case data do
      <<_::binary-size(width), tail::binary>> -> read_string(tail, original, width, size + width)
      _ -> :error
    end
  end
end
