defmodule FormatParser.Audio.AACConfig do
  @moduledoc """
  Reads AAC program configuration elements without decoding spectral data.
  """

  @rates [
    96_000,
    88_200,
    64_000,
    48_000,
    44_100,
    32_000,
    24_000,
    22_050,
    16_000,
    12_000,
    11_025,
    8_000,
    7_350
  ]

  @doc "Returns the sample rate for an AAC sampling frequency index."
  @spec rate(non_neg_integer()) :: pos_integer() | nil
  def rate(index), do: Enum.at(@rates, index)

  @doc "Maps an ADTS channel configuration to a channel count; zero requires a PCE."
  @spec channels(non_neg_integer()) :: pos_integer() | nil
  def channels(index), do: %{1 => 1, 2 => 2, 3 => 3, 4 => 4, 5 => 5, 6 => 6, 7 => 8}[index]

  @doc "Maps the two-bit profile indicator to the corresponding AAC object type."
  @spec profile(non_neg_integer()) :: atom() | nil
  def profile(index), do: %{0 => :main, 1 => :lc, 2 => :ssr, 3 => :ltp}[index]

  @doc "Reads a PCE at its current bit offset, returning the remaining bitstream."
  @spec pce(bitstring()) :: {map(), bitstring()} | nil
  def pce(
        <<tag::4, object::2, rate_index::4, front::4, side::4, back::4, lfe::2, associated::3,
          coupling::4, rest::bitstring>>
      )
      when rate_index < 13 do
    with {mono, rest} <- optional(rest, 4),
         {stereo, rest} <- optional(rest, 4),
         {matrix, rest} <- optional(rest, 3),
         {front, rest} <- elements(rest, front, 5),
         {side, rest} <- elements(rest, side, 5),
         {back, rest} <- elements(rest, back, 5),
         {lfe, rest} <- elements(rest, lfe, 4),
         {associated, rest} <- elements(rest, associated, 4),
         {coupling, rest} <- elements(rest, coupling, 5),
         {comment, rest} <- comment(rest) do
      %{
        element_instance_tag: tag,
        profile: profile(object),
        audio_object_type: object + 1,
        sampling_frequency_index: rate_index,
        sample_rate_hz: rate(rate_index),
        mono_mixdown_element: mono,
        stereo_mixdown_element: stereo,
        matrix_mixdown: matrix_mixdown(matrix),
        front_elements: channel_elements(front),
        side_elements: channel_elements(side),
        back_elements: channel_elements(back),
        lfe_elements: lfe,
        associated_data_elements: associated,
        coupling_elements: coupling_elements(coupling),
        channels: count_channels(front ++ side ++ back) + length(lfe),
        comment: comment
      }
      |> then(&{&1, rest})
    else
      _ -> nil
    end
  end

  def pce(_), do: nil

  defp optional(<<0::1, rest::bitstring>>, _), do: {nil, rest}

  defp optional(<<1::1, rest::bitstring>>, bits) do
    case rest do
      <<value::size(bits), rest::bitstring>> -> {value, rest}
      _ -> nil
    end
  end

  defp optional(_, _), do: nil

  defp elements(rest, count, bits) when bit_size(rest) >= count * bits do
    <<values::bitstring-size(count * bits), rest::bitstring>> = rest
    {for(<<value::size(bits) <- values>>, do: value), rest}
  end

  defp elements(_, _, _), do: nil

  defp comment(rest) do
    # The input ends on a byte boundary; align to the next byte in the original stream.
    skip = rem(bit_size(rest), 8)

    case rest do
      <<_::size(skip), length::8, comment::binary-size(length), rest::bitstring>> ->
        {:binary.copy(comment), rest}

      _ ->
        nil
    end
  end

  defp matrix_mixdown(nil), do: nil
  defp matrix_mixdown(value), do: %{index: div(value, 2), pseudo_surround: rem(value, 2) == 1}

  defp channel_elements(values) do
    Enum.map(values, fn value -> %{channel_pair: value >= 16, tag: rem(value, 16)} end)
  end

  defp coupling_elements(values) do
    Enum.map(values, fn value -> %{independent_switch: value >= 16, tag: rem(value, 16)} end)
  end

  defp count_channels(values),
    do: Enum.reduce(values, 0, fn value, n -> n + if(value >= 16, do: 2, else: 1) end)
end
