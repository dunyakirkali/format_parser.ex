defmodule FormatParser.Image.JXLColor do
  @moduledoc false
  alias FormatParser.Image.JXLBits, as: Bits

  @doc "Default color encoding fields."
  @spec default() :: map()
  def default do
    %{
      space: :rgb,
      icc_profile_present: false,
      white_point: :d65,
      primaries: :srgb,
      transfer_function: :srgb,
      rendering_intent: :relative
    }
  end

  @doc "Reads enumerated or custom JPEG XL color encoding."
  @spec parse({binary(), non_neg_integer()}) :: {map(), {binary(), non_neg_integer()}}
  def parse(bits) do
    case Bits.read(bits, 1) do
      {1, bits} -> {default(), bits}
      {0, bits} -> explicit(bits)
    end
  end

  defp explicit(bits) do
    {icc, bits} = Bits.read(bits, 1)
    {space, bits} = Bits.enum(bits)
    space = Map.get(%{0 => :rgb, 1 => :gray, 2 => :xyb, 3 => :unknown}, space, space)

    if icc == 1 do
      {%{space: space, icc_profile_present: true}, bits}
    else
      {white, bits} = white(bits, space)
      {primaries, bits} = primaries(bits, space)
      {transfer, bits} = transfer(bits, space)
      {intent, bits} = Bits.enum(bits)

      {%{
         space: space,
         icc_profile_present: false,
         white_point: white,
         primaries: primaries,
         transfer_function: transfer,
         rendering_intent:
           Map.get(
             %{0 => :perceptual, 1 => :relative, 2 => :saturation, 3 => :absolute},
             intent,
             intent
           )
       }, bits}
    end
  end

  defp white(bits, :xyb), do: {:d65, bits}

  defp white(bits, _) do
    case Bits.enum(bits) do
      {2, bits} -> xy(bits)
      {value, bits} -> {Map.get(%{1 => :d65, 10 => :e, 11 => :dci}, value, value), bits}
    end
  end

  defp primaries(bits, space) when space in [:gray, :xyb], do: {nil, bits}

  defp primaries(bits, _) do
    case Bits.enum(bits) do
      {2, bits} ->
        {red, bits} = xy(bits)
        {green, bits} = xy(bits)
        {blue, bits} = xy(bits)
        {%{red: red, green: green, blue: blue}, bits}

      {value, bits} ->
        {Map.get(%{1 => :srgb, 9 => :bt2100, 11 => :p3}, value, value), bits}
    end
  end

  defp xy(bits) do
    {x, bits} = coordinate(bits)
    {y, bits} = coordinate(bits)
    {{x, y}, bits}
  end

  defp coordinate(bits) do
    {value, bits} = Bits.u32(bits, {{19, 0}, {19, 524_288}, {20, 1_048_576}, {21, 2_097_152}})
    signed = if rem(value, 2) == 0, do: div(value, 2), else: -div(value + 1, 2)
    {signed / 1_000_000, bits}
  end

  defp transfer(bits, :xyb), do: {%{gamma: 1 / 3}, bits}

  defp transfer(bits, _) do
    case Bits.read(bits, 1) do
      {1, bits} ->
        {gamma, bits} = Bits.read(bits, 24)
        {%{gamma: gamma / 10_000_000}, bits}

      {0, bits} ->
        {value, bits} = Bits.enum(bits)

        {Map.get(
           %{
             1 => :bt709,
             2 => :unknown,
             8 => :linear,
             13 => :srgb,
             16 => :pq,
             17 => :dci,
             18 => :hlg
           },
           value,
           value
         ), bits}
    end
  end

  @doc "Default tone mapping fields."
  @spec default_tone() :: map()
  def default_tone,
    do: %{intensity_target: 255, min_nits: 0, relative_to_max_display: false, linear_below: 0}

  @doc "Reads optional tone mapping metadata."
  @spec tone({binary(), non_neg_integer()}) :: {map(), {binary(), non_neg_integer()}}
  def tone(bits) do
    case Bits.read(bits, 1) do
      {1, bits} ->
        {default_tone(), bits}

      {0, bits} ->
        {target, bits} = Bits.half(bits)
        {minimum, bits} = Bits.half(bits)
        {relative, bits} = Bits.read(bits, 1)
        {linear, bits} = Bits.half(bits)

        {%{
           intensity_target: target,
           min_nits: minimum,
           relative_to_max_display: relative == 1,
           linear_below: linear
         }, bits}
    end
  end
end
