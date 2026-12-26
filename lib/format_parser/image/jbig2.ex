defmodule FormatParser.Image.JBIG2 do
  @moduledoc """
  Reads standalone JBIG2 file and segment headers, page geometry, resolution,
  striping and extension metadata without decoding bitmap data. Supports both
  sequential and random-access organization. Malformed files return diagnostics
  and retain metadata that could be read safely.
  """
  alias FormatParser.Image
  alias FormatParser.Image.{JBIG2Header, JBIG2Segment}

  @max_segments 10_000
  @max_references 65_536
  @max_extension_bytes 1024 * 1024

  @doc "Reads JBIG2 metadata from a standalone file."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(<<0x97, "JB2", 0x0D, 0x0A, 0x1A, 0x0A, rest::binary>>) do
    state = %{
      segments_left: @max_segments,
      references_left: @max_references,
      extension_bytes_left: @max_extension_bytes,
      last_number: nil,
      warnings: [],
      complete: true,
      end_of_file: false,
      trailing_bytes: 0
    }

    case JBIG2Header.file(rest) do
      {:ok, header, data, offset} ->
        state = if header.reserved_flags == 0, do: state, else: warn(state, :reserved_file_flags)
        {segments, state} = scan_file(header.organization, data, offset, state)
        summarize(header, segments, state)

      {:error, reason} ->
        summarize(%{}, [], incomplete(state, reason))
    end
  end

  def parse(file), do: {:error, file}

  defp scan_file(:sequential, data, offset, state),
    do: sequential(data, offset, state, [])

  defp scan_file(:random_access, data, offset, state),
    do: random_headers(data, offset, state, [])

  defp sequential(<<>>, _, state, acc),
    do: {Enum.reverse(acc), state}

  defp sequential(data, offset, state, acc) do
    case read_header(data, offset, state) do
      {:ok, header, rest, state} ->
        body_offset = offset + header.header_length

        case read_body(header, rest, body_offset, state) do
          {:ok, segment, remaining, state} ->
            next_sequential(segment, remaining, state, [segment | acc])

          {:stop, segment, state} ->
            {Enum.reverse([segment | acc]), state}
        end

      {:error, state} ->
        {Enum.reverse(acc), state}
    end
  end

  defp next_sequential(%{type: 51}, remaining, state, acc),
    do: {Enum.reverse(acc), eof(state, remaining)}

  defp next_sequential(segment, remaining, state, acc),
    do: sequential(remaining, segment.data_offset + segment.length, state, acc)

  defp random_headers(<<>>, _, state, acc),
    do: {Enum.reverse(acc), incomplete(state, :missing_end_of_file_header)}

  defp random_headers(data, offset, state, acc) do
    case read_header(data, offset, state) do
      {:ok, header, rest, state} ->
        next_offset = offset + header.header_length
        next_random_header(header, rest, next_offset, state, [header | acc])

      {:error, state} ->
        {Enum.reverse(acc), state}
    end
  end

  defp next_random_header(%{type: 51}, rest, offset, state, acc),
    do: random_bodies(Enum.reverse(acc), rest, offset, state, [])

  defp next_random_header(_, rest, offset, state, acc),
    do: random_headers(rest, offset, state, acc)

  defp random_bodies([], remaining, _, state, acc),
    do: {Enum.reverse(acc), eof(state, remaining)}

  defp random_bodies([header | headers], data, offset, state, acc) do
    case read_body(header, data, offset, state) do
      {:ok, segment, remaining, state} ->
        random_bodies(headers, remaining, offset + segment.length, state, [segment | acc])

      {:stop, segment, state} ->
        {Enum.reverse([segment | acc]) ++ headers, state}
    end
  end

  defp read_header(_, offset, %{segments_left: 0} = state),
    do: {:error, incomplete(state, {:segment_limit, offset})}

  defp read_header(data, offset, state) do
    case JBIG2Header.segment(data, offset, state.references_left) do
      {:ok, header, remaining, budget} ->
        state = validate_header(header, state)

        state = %{
          state
          | segments_left: state.segments_left - 1,
            references_left: budget,
            last_number: header.number
        }

        {:ok, header, remaining, state}

      {:error, reason} ->
        {:error, incomplete(state, {reason, offset})}
    end
  end

  defp validate_header(header, state) do
    checks = [
      {not is_nil(state.last_number) and header.number <= state.last_number,
       :non_increasing_segment_number},
      {Enum.any?(header.referred_to_segments, &(&1 >= header.number)),
       :invalid_segment_reference},
      {header.type == 51 and (header.page != 0 or header.length != 0), :invalid_end_of_file},
      {header.type in [48, 49, 50] and header.page == 0, :invalid_page_association}
    ]

    Enum.reduce(checks, state, fn {invalid, reason}, state ->
      if invalid, do: warn(state, {reason, header.number}), else: state
    end)
  end

  # For streaming regions with indeterminate length, a metadata-only reader
  # must not mistake compressed bytes for the next header.
  defp read_body(%{length: nil} = header, _, offset, state) do
    segment = Map.put(header, :data_offset, offset)
    {:stop, segment, incomplete(state, {:unknown_segment_length, header.number})}
  end

  defp read_body(%{length: length} = header, data, offset, state) do
    segment = Map.put(header, :data_offset, offset)

    case data do
      <<body::binary-size(length), remaining::binary>> ->
        {segment, budget, warnings} =
          JBIG2Segment.decode(segment, body, state.extension_bytes_left)

        state =
          Enum.reduce(warnings, %{state | extension_bytes_left: budget}, fn reason, state ->
            warn(state, {reason, header.number})
          end)

        {:ok, segment, remaining, state}

      _ ->
        segment = Map.merge(segment, %{truncated: true, available_length: byte_size(data)})
        {:stop, segment, incomplete(state, {:truncated_segment_body, header.number})}
    end
  end

  defp eof(state, remaining) do
    state = %{state | end_of_file: true, trailing_bytes: byte_size(remaining)}
    if remaining == <<>>, do: state, else: warn(state, :trailing_data)
  end

  defp summarize(header, segments, state) do
    {pages, state} = pages(segments, state)
    dimension_page = Enum.find(pages, &(&1.page == 1))
    state = check_page_count(header, pages, state)

    intrinsics =
      Map.merge(header, %{
        pages: pages,
        page_count: length(pages),
        segment_count: length(segments),
        segments: segments,
        complete: state.complete,
        end_of_file: state.end_of_file,
        trailing_bytes: state.trailing_bytes,
        warnings: Enum.reverse(state.warnings)
      })

    %Image{
      format: :jb2,
      width_px: if(dimension_page, do: dimension_page.width_px),
      height_px: if(dimension_page, do: dimension_page.height_px),
      intrinsics: intrinsics
    }
  end

  defp pages(segments, state) do
    {indexed, state} = Enum.reduce(segments, {%{}, state}, &page_segment/2)

    pages =
      indexed
      |> Map.values()
      |> Enum.sort_by(& &1.page)
      |> Enum.map(fn page ->
        page
        |> Map.update!(:stripe_end_rows, &Enum.reverse/1)
        |> Map.drop([:last_stripe, :stripe_valid, :region_after_stripe])
      end)

    state =
      Enum.reduce(pages, state, fn page, acc ->
        if page.end_of_page, do: acc, else: warn(acc, {:missing_end_of_page, page.page})
      end)

    {pages, state}
  end

  defp page_segment(%{page_information: information, page: number} = segment, {pages, state})
       when number > 0 do
    if Map.has_key?(pages, number) do
      {pages, warn(state, {:duplicate_page_information, number})}
    else
      page =
        Map.merge(information, %{
          page: number,
          information_segment: segment.number,
          end_of_page: false,
          stripe_end_rows: [],
          last_stripe: nil,
          stripe_valid: true,
          region_after_stripe: false
        })

      {Map.put(pages, number, page), state}
    end
  end

  defp page_segment(%{type: 51}, acc), do: acc

  defp page_segment(%{page: number, data_offset: _} = segment, {pages, state}) when number > 0 do
    case Map.fetch(pages, number) do
      {:ok, page} ->
        {page, state} = update_page(page, segment, state)
        {Map.put(pages, number, page), state}

      :error ->
        {pages, warn(state, {:segment_without_page_information, segment.number})}
    end
  end

  defp page_segment(_, acc), do: acc

  defp update_page(%{end_of_page: true} = page, segment, state),
    do: {page, warn(state, {:segment_after_end_of_page, segment.number})}

  defp update_page(page, %{end_row: row}, state) do
    valid = stripe_valid?(page, row)

    page = %{
      page
      | stripe_end_rows: [row | page.stripe_end_rows],
        last_stripe: row,
        stripe_valid: page.stripe_valid and valid,
        region_after_stripe: false
    }

    {page, if(valid, do: state, else: warn(state, {:invalid_stripe, page.page}))}
  end

  defp update_page(page, %{type: 50}, state),
    do: {%{page | stripe_valid: false}, state}

  defp update_page(page, %{type: 49, length: 0}, state) do
    page = %{page | end_of_page: true}
    finish_page(page, state)
  end

  defp update_page(page, %{type: type, data_offset: _}, state) do
    {if(JBIG2Segment.region?(type), do: %{page | region_after_stripe: true}, else: page), state}
  end

  defp update_page(page, _, state), do: {page, state}

  defp stripe_valid?(page, row) do
    previous = page.last_stripe || -1

    page.striped and row > previous and row < 0xFFFFFFFF and
      row - previous <= page.maximum_stripe_size and
      (is_nil(page.height_px) or row < page.height_px)
  end

  defp finish_page(%{height_unknown: false} = page, state), do: {page, state}

  defp finish_page(page, state) do
    if page.stripe_valid and not page.region_after_stripe and not is_nil(page.last_stripe) do
      {%{page | height_px: page.last_stripe + 1}, state}
    else
      {page, warn(state, {:unresolved_page_height, page.page})}
    end
  end

  defp check_page_count(%{declared_page_count: count}, pages, %{complete: true} = state)
       when is_integer(count) and count != length(pages),
       do: warn(state, {:page_count_mismatch, count, length(pages)})

  defp check_page_count(_, _, state), do: state

  defp incomplete(state, warning), do: warn(%{state | complete: false}, warning)
  defp warn(state, warning), do: %{state | warnings: [warning | state.warnings]}
end
