defmodule FormatParser.Image.JBIG2Header do
  @moduledoc false
  import Bitwise

  @types %{
    0 => :symbol_dictionary,
    4 => :intermediate_text_region,
    6 => :immediate_text_region,
    7 => :immediate_lossless_text_region,
    16 => :pattern_dictionary,
    20 => :intermediate_halftone_region,
    22 => :immediate_halftone_region,
    23 => :immediate_lossless_halftone_region,
    36 => :intermediate_generic_region,
    38 => :immediate_generic_region,
    39 => :immediate_lossless_generic_region,
    40 => :intermediate_generic_refinement_region,
    42 => :immediate_generic_refinement_region,
    43 => :immediate_lossless_generic_refinement_region,
    48 => :page_information,
    49 => :end_of_page,
    50 => :end_of_stripe,
    51 => :end_of_file,
    52 => :profiles,
    53 => :tables,
    54 => :colour_palette,
    62 => :extension
  }

  @doc "Reads the standalone file header following the magic signature."
  @spec file(binary()) :: {:ok, map(), binary(), non_neg_integer()} | {:error, atom()}
  def file(<<flags, rest::binary>>) do
    header = %{
      flags: flags,
      organization: if(bit?(flags, 0), do: :sequential, else: :random_access),
      page_count_unknown: bit?(flags, 1),
      extended_adaptive_templates: bit?(flags, 2),
      colour_extension: bit?(flags, 3),
      reserved_flags: flags >>> 4
    }

    case {header.page_count_unknown, rest} do
      {true, _} ->
        {:ok, Map.put(header, :declared_page_count, nil), rest, 9}

      {false, <<count::32, tail::binary>>} ->
        {:ok, Map.put(header, :declared_page_count, count), tail, 13}

      _ ->
        {:error, :truncated_page_count}
    end
  end

  def file(_), do: {:error, :truncated_file_header}

  @doc "Reads a single segment header and decrements the reference budget."
  @spec segment(binary(), non_neg_integer(), non_neg_integer()) ::
          {:ok, map(), binary(), non_neg_integer()} | {:error, atom()}
  def segment(<<number::32, flags, rest::binary>> = data, offset, budget) do
    with {:ok, count, retention, tail} <- reference_count(rest, budget),
         {:ok, references, tail} <- references(tail, number, count),
         {:ok, page, length, remaining} <- association(tail, bit?(flags, 6)) do
      header_length = byte_size(data) - byte_size(remaining)
      type = flags &&& 0x3F

      segment = %{
        number: number,
        type: type,
        name: Map.get(@types, type, :unknown),
        flags: flags,
        deferred_non_retain: bit?(flags, 7),
        page_association_size: if(bit?(flags, 6), do: 4, else: 1),
        page: page,
        referred_to_count: count,
        referred_to_segments: references,
        retention_flags: retention,
        header_offset: offset,
        header_length: header_length,
        declared_length: length,
        length: if(length == 0xFFFFFFFF, do: nil, else: length)
      }

      {:ok, segment, remaining, budget - count}
    end
  end

  def segment(_, _, _), do: {:error, :truncated_segment_header}

  defp reference_count(<<count::3, retention::5, rest::binary>>, budget) when count <= 4 do
    if count <= budget,
      do: {:ok, count, <<retention>>, rest},
      else: {:error, :reference_limit}
  end

  defp reference_count(<<7::3, count::29, rest::binary>>, budget) when count >= 5 do
    bytes = div(count + 8, 8)

    cond do
      count > budget ->
        {:error, :reference_limit}

      byte_size(rest) < bytes ->
        {:error, :truncated_retention_flags}

      true ->
        <<flags::binary-size(bytes), tail::binary>> = rest
        {:ok, count, :binary.copy(flags), tail}
    end
  end

  defp reference_count(<<code::3, _::bitstring>>, _) when code in [5, 6],
    do: {:error, :invalid_reference_count}

  defp reference_count(_, _), do: {:error, :truncated_or_invalid_reference_count}

  defp references(data, number, count) do
    width = reference_width(number)
    size = div(width, 8) * count

    case data do
      <<refs::binary-size(size), rest::binary>> ->
        {:ok, for(<<ref::size(width) <- refs>>, do: ref), rest}

      _ ->
        {:error, :truncated_references}
    end
  end

  defp reference_width(number) when number <= 256, do: 8
  defp reference_width(number) when number <= 65_536, do: 16
  defp reference_width(_), do: 32

  defp association(<<page::32, length::32, rest::binary>>, true),
    do: {:ok, page, length, rest}

  defp association(<<page, length::32, rest::binary>>, false),
    do: {:ok, page, length, rest}

  defp association(_, _), do: {:error, :truncated_page_association_or_length}

  @doc "Returns whether a numbered flag bit is set."
  @spec bit?(non_neg_integer(), non_neg_integer()) :: boolean()
  def bit?(flags, bit), do: (flags &&& 1 <<< bit) != 0
end
