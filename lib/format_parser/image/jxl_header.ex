defmodule FormatParser.Image.JXLHeader do
  @moduledoc false
  import Bitwise
  alias FormatParser.Image.{JXLBits, JXLColor}
  alias JXLBits, as: Bits

  @dimension_choices {{9, 1}, {13, 1}, {18, 1}, {30, 1}}
  @preview_choices {{6, 1}, {8, 65}, {10, 321}, {12, 1345}}
  @preview_div8 {16, 32, {5, 1}, {9, 33}}
  @ratios {{1, 1}, {12, 10}, {4, 3}, {3, 2}, {16, 9}, {5, 4}, {2, 1}}
  @max_channels 256

  @doc "Reads image size and metadata headers, preserving size if later fields are truncated."
  @spec parse(binary()) :: {map(), [term()]}
  def parse(<<0xFF, 0x0A, _::binary>> = data) do
    {size, bits} = size_header({data, 16}, :image)
    {metadata, warnings} = metadata_header(bits)
    {Map.merge(size, metadata), warnings}
  catch
    {:jxl_header, reason} -> {%{}, [reason]}
  end

  def parse(_), do: {%{}, [:missing_codestream_signature]}

  defp size_header(bits, kind) do
    {small, bits} = Bits.read(bits, 1)
    {height, bits} = dimension(bits, kind, small)
    {ratio, bits} = Bits.read(bits, 3)
    {width, bits} = width(bits, height, ratio, kind, small)
    {%{width_px: width, height_px: height, aspect_ratio_code: ratio}, bits}
  end

  defp dimension(bits, :image, 1) do
    {value, bits} = Bits.read(bits, 5)
    {(value + 1) * 8, bits}
  end

  defp dimension(bits, :image, 0), do: Bits.u32(bits, @dimension_choices)
  defp dimension(bits, :preview, 0), do: Bits.u32(bits, @preview_choices)

  defp dimension(bits, :preview, 1) do
    {value, bits} = Bits.u32(bits, @preview_div8)
    {value * 8, bits}
  end

  defp width(bits, _, 0, kind, small), do: dimension(bits, kind, small)

  defp width(bits, height, ratio, _, _) do
    {n, d} = elem(@ratios, ratio - 1)
    {div(height * n, d), bits}
  end

  defp metadata_header(bits) do
    case Bits.read(bits, 1) do
      {1, {_, pos}} -> {Map.put(defaults(), :metadata_header_bits, pos), []}
      {0, bits} -> explicit(bits)
    end
  catch
    {:jxl_header, reason} -> {%{metadata_header_complete: false}, [reason]}
  end

  defp defaults do
    %{
      metadata_header_complete: true,
      orientation: 1,
      intrinsic_size: nil,
      preview_size: nil,
      animation: nil,
      bit_depth: depth_default(),
      modular_16_bit_buffer_sufficient: true,
      extra_channels: [],
      extra_channel_count: 0,
      xyb_encoded: true,
      color_encoding: JXLColor.default(),
      tone_mapping: JXLColor.default_tone(),
      extensions: []
    }
  end

  defp explicit(bits) do
    {extra, bits} = Bits.read(bits, 1)
    {info, bits} = optional_fields(bits, extra)
    {depth, bits} = depth(bits)
    {modular, bits} = Bits.read(bits, 1)
    {count, bits} = Bits.u32(bits, {0, 1, {4, 2}, {12, 1}})
    if count > @max_channels, do: throw({:jxl_header, :extra_channel_limit})

    {channels, bits} =
      Enum.map_reduce(List.duplicate(nil, count), bits, fn _, state -> channel(state) end)

    {xyb, bits} = Bits.read(bits, 1)
    {color, bits} = JXLColor.parse(bits)
    {tone, bits} = if extra == 1, do: JXLColor.tone(bits), else: {JXLColor.default_tone(), bits}
    {extensions, {_, pos}} = extensions(bits)

    {Map.merge(info, %{
       metadata_header_complete: true,
       metadata_header_bits: pos,
       bit_depth: depth,
       modular_16_bit_buffer_sufficient: modular == 1,
       extra_channels: channels,
       extra_channel_count: count,
       xyb_encoded: xyb == 1,
       color_encoding: color,
       tone_mapping: tone,
       extensions: extensions
     }), []}
  end

  defp optional_fields(bits, 0),
    do: {Map.take(defaults(), [:orientation, :intrinsic_size, :preview_size, :animation]), bits}

  defp optional_fields(bits, 1) do
    {orientation, bits} = Bits.read(bits, 3)
    {intrinsic, bits} = optional(bits, &size_header(&1, :image))
    {preview, bits} = optional(bits, &size_header(&1, :preview))
    {animation, bits} = optional(bits, &animation/1)

    {%{
       orientation: orientation + 1,
       intrinsic_size: intrinsic,
       preview_size: preview,
       animation: animation
     }, bits}
  end

  defp optional(bits, fun) do
    case Bits.read(bits, 1) do
      {1, bits} -> fun.(bits)
      {0, bits} -> {nil, bits}
    end
  end

  defp animation(bits) do
    {n, bits} = Bits.u32(bits, {100, 1000, {10, 1}, {30, 1}})
    {d, bits} = Bits.u32(bits, {1, 1001, {8, 1}, {10, 1}})
    {loops, bits} = Bits.u32(bits, {0, {3, 0}, {16, 0}, {32, 0}})
    {timecodes, bits} = Bits.read(bits, 1)

    {%{
       ticks_per_second_numerator: n,
       ticks_per_second_denominator: d,
       loop_count: loops,
       timecodes: timecodes == 1
     }, bits}
  end

  defp depth_default, do: %{bits_per_sample: 8, floating_point: false, exponent_bits: 0}

  defp depth(bits) do
    case Bits.read(bits, 1) do
      {0, bits} ->
        {depth, bits} = Bits.u32(bits, {8, 10, 12, {6, 1}})
        if depth > 31, do: throw({:jxl_header, :invalid_bit_depth})
        {%{bits_per_sample: depth, floating_point: false, exponent_bits: 0}, bits}

      {1, bits} ->
        {depth, bits} = Bits.u32(bits, {32, 16, 24, {6, 1}})
        {exponent, bits} = Bits.read(bits, 4)
        exponent = exponent + 1

        if exponent not in 2..8 or (depth - exponent - 1) not in 2..23,
          do: throw({:jxl_header, :invalid_bit_depth})

        {%{bits_per_sample: depth, floating_point: true, exponent_bits: exponent}, bits}
    end
  end

  defp channel(bits) do
    case Bits.read(bits, 1) do
      {1, bits} ->
        {%{
           type: :alpha,
           bit_depth: depth_default(),
           dim_shift: 0,
           name: "",
           alpha_associated: false
         }, bits}

      {0, bits} ->
        explicit_channel(bits)
    end
  end

  defp explicit_channel(bits) do
    {type, bits} = Bits.enum(bits)
    {depth, bits} = depth(bits)
    {shift, bits} = Bits.u32(bits, {0, 3, 4, {3, 1}})
    if shift > 3, do: throw({:jxl_header, :invalid_channel_shift})
    {name, bits} = Bits.name(bits)

    type =
      Map.get(
        %{
          0 => :alpha,
          1 => :depth,
          2 => :spot_color,
          3 => :selection_mask,
          4 => :black,
          5 => :cfa,
          6 => :thermal,
          16 => :optional
        },
        type,
        type
      )

    {details, bits} = channel_details(bits, type)
    {Map.merge(%{type: type, bit_depth: depth, dim_shift: shift, name: name}, details), bits}
  end

  defp channel_details(bits, :alpha) do
    {associated, bits} = Bits.read(bits, 1)
    {%{alpha_associated: associated == 1}, bits}
  end

  defp channel_details(bits, :spot_color) do
    {values, bits} =
      Enum.map_reduce([:red, :green, :blue, :solidity], bits, fn key, state ->
        {value, state} = Bits.half(state)
        {{key, value}, state}
      end)

    {%{spot_color: Map.new(values)}, bits}
  end

  defp channel_details(bits, :cfa) do
    {value, bits} = Bits.u32(bits, {1, {2, 0}, {4, 3}, {8, 19}})
    {%{cfa_channel: value}, bits}
  end

  defp channel_details(bits, _), do: {%{}, bits}

  defp extensions(bits) do
    {mask, bits} = Bits.u64(bits)
    flags = Enum.filter(0..63, &((mask &&& 1 <<< &1) != 0))

    {sizes, bits} =
      Enum.map_reduce(flags, bits, fn index, state ->
        {length, state} = Bits.u64(state)
        {%{index: index, bit_length: length}, state}
      end)

    {sizes, Bits.skip(bits, Enum.sum(Enum.map(sizes, & &1.bit_length)))}
  end
end
