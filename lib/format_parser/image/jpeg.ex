defmodule FormatParser.Image.JPEG do
  @moduledoc """
  JPEG marker and metadata reader. Walks marker segments and skips entropy-coded
  scan data without decoding pixels. Metadata after scans is included.

  Standard frame, scan, table and application headers are extracted, with a
  marker inventory and bounded raw payloads for unrecognized segments. The
  warnings list reports structural issues found, not full image conformance.
  """
  alias FormatParser.Image
  alias FormatParser.Image.JPEGSegments

  @budget 16 * 1024 * 1024
  @max_segments 10_000
  @sof_codes [0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF, 0xF7]
  @names %{
    0xC4 => :dht,
    0xCC => :dac,
    0xD8 => :soi,
    0xD9 => :eoi,
    0xDA => :sos,
    0xDB => :dqt,
    0xDC => :dnl,
    0xDD => :dri,
    0xDE => :dhp,
    0xDF => :exp,
    0xFE => :com,
    1 => :tem
  }

  @doc "Extracts JPEG metadata from a binary without pixel decompression."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(<<0xFF, 0xD8, rest::binary>>) do
    state = %{
      metadata: %{},
      segments: [record(0xD8, 0, 0, 2)],
      warnings: [],
      budget: @budget,
      count: 1,
      ended: false,
      entropy_bytes: 0,
      restart_markers: %{}
    }

    rest |> markers(2, state) |> finish()
  end

  def parse(file), do: {:error, file}

  defp markers(_, _, %{count: count} = state) when count >= @max_segments,
    do: warn(state, :segment_limit_reached)

  defp markers(<<>>, _, state), do: state

  defp markers(<<0xFF, 0xFF, _::binary>> = data, offset, state),
    do: markers(binary_part(data, 1, byte_size(data) - 1), offset + 1, state)

  defp markers(<<0xFF, 0xD9, trailing::binary>>, offset, state) do
    state = add_segment(state, 0xD9, 0, offset, 2)

    %{
      state
      | ended: true,
        metadata: Map.put(state.metadata, :trailing_bytes, byte_size(trailing))
    }
  end

  defp markers(<<0xFF, code, rest::binary>>, offset, state)
       when code in 0xD0..0xD8 or code == 1 do
    state = add_segment(state, code, 0, offset, 2)
    state = if code == 0xD8, do: warn(state, :unexpected_soi), else: state
    markers(rest, offset + 2, state)
  end

  defp markers(<<0xFF, code, length::16, rest::binary>>, offset, state)
       when code not in [0, 0xFF] and length >= 2 do
    payload_size = length - 2

    case rest do
      <<data::binary-size(payload_size), tail::binary>> ->
        state = add_segment(state, code, payload_size, offset, length + 2)
        state = consume(code, data, state)
        after_segment(code, tail, offset + length + 2, state)

      _ ->
        warn(state, {:truncated_segment, code, offset})
    end
  end

  defp markers(_, offset, state), do: warn(state, {:invalid_marker_or_length, offset})

  defp after_segment(0xDA, data, offset, state), do: entropy(data, offset, state)
  defp after_segment(_, data, offset, state), do: markers(data, offset, state)

  # Search only for marker prefixes, skipping potentially large spans with a
  # binary search. FF00 is a stuffed literal byte; RSTn stays inside the scan.
  defp entropy(data, offset, state), do: entropy(data, offset, state, 0)

  # Accumulate bytes across stuffed literals without rebuilding the state for each FF00.
  defp entropy(data, offset, state, pending) do
    case :binary.match(data, <<0xFF>>) do
      {index, 1} ->
        <<_::binary-size(index), marker::binary>> = data
        entropy_marker(marker, offset + index, state, pending + index)

      :nomatch ->
        %{state | entropy_bytes: state.entropy_bytes + pending + byte_size(data)}
    end
  end

  defp entropy_marker(<<0xFF, 0, rest::binary>>, offset, state, pending),
    do: entropy(rest, offset + 2, state, pending + 2)

  defp entropy_marker(<<0xFF, 0xFF, _::binary>> = data, offset, state, pending),
    do: entropy_marker(binary_part(data, 1, byte_size(data) - 1), offset + 1, state, pending + 1)

  defp entropy_marker(<<0xFF, code, rest::binary>>, offset, state, pending)
       when code in 0xD0..0xD7 do
    counts = Map.update(state.restart_markers, code - 0xD0, 1, &(&1 + 1))
    entropy(rest, offset + 2, %{state | restart_markers: counts}, pending)
  end

  defp entropy_marker(data, offset, state, pending),
    do: markers(data, offset, %{state | entropy_bytes: state.entropy_bytes + pending})

  defp consume(code, data, state) when byte_size(data) > state.budget,
    do: warn(state, {:metadata_limit_reached, code})

  defp consume(code, data, state) do
    state = %{state | budget: state.budget - byte_size(data)}

    case JPEGSegments.decode(code, data) do
      {:ok, key, value} ->
        put(state, key, value)

      :unknown ->
        put(state, :opaque_segments, %{marker: code, data: :binary.copy(data)})

      :invalid ->
        state
        |> warn({:invalid_segment, code})
        |> put(:opaque_segments, %{marker: code, data: :binary.copy(data)})
    end
  end

  defp put(state, key, value),
    do: %{state | metadata: Map.update(state.metadata, key, [value], &[value | &1])}

  defp add_segment(state, code, length, offset, total),
    do: %{
      state
      | count: state.count + 1,
        segments: [record(code, length, offset, total) | state.segments]
    }

  defp record(code, length, offset, total),
    do: %{
      marker: code,
      name: marker_name(code),
      offset: offset,
      payload_bytes: length,
      segment_bytes: total
    }

  defp marker_name(code) when code in @sof_codes, do: :sof
  defp marker_name(code) when code in 0xE0..0xEF, do: :app
  defp marker_name(code) when code in 0xD0..0xD7, do: :rst
  defp marker_name(code), do: Map.get(@names, code, :unknown)
  defp warn(state, warning), do: %{state | warnings: [warning | state.warnings]}

  defp finish(state) do
    state = if state.ended, do: state, else: warn(state, :missing_eoi)

    metadata =
      Map.new(state.metadata, fn {key, value} ->
        {key, if(is_list(value), do: Enum.reverse(value), else: value)}
      end)

    frame = metadata |> Map.get(:frames, []) |> List.first()
    state = if frame, do: state, else: warn(state, :missing_frame)
    width = if frame, do: frame.width_px, else: nil
    height = height(frame, metadata)

    intrinsics =
      metadata
      |> JPEGSegments.assemble()
      |> Map.merge(%{
        segments: Enum.reverse(state.segments),
        warnings: Enum.reverse(state.warnings),
        entropy_bytes: state.entropy_bytes,
        restart_markers: state.restart_markers
      })

    %Image{format: :jpg, width_px: width, height_px: height, intrinsics: intrinsics}
  end

  defp height(nil, _), do: nil

  defp height(%{height_px: 0}, metadata),
    do: metadata |> Map.get(:number_of_lines, []) |> List.first()

  defp height(frame, _), do: frame.height_px
end
