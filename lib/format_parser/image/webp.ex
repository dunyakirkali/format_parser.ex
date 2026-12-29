defmodule FormatParser.Image.WebP do
  @moduledoc """
  Reads WebP RIFF chunks, image headers, animation frame metadata and embedded
  profiles without decoding image or alpha pixels. Unknown chunks are retained
  within bounded metadata budgets. Partial files produce diagnostic warnings.
  """
  import Bitwise
  alias FormatParser.Image
  alias FormatParser.Metadata.{Exif, ICC}
  alias FormatParser.RIFFChunk

  @max_chunks 10_000
  @max_metadata 16 * 1024 * 1024
  @profiles ["ICCP", "EXIF", "XMP "]
  @bitstreams ["VP8 ", "VP8L"]

  @doc "Reads a RIFF WebP image and its metadata."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(<<"RIFF", size::little-32, "WEBP", rest::binary>>) do
    state = %{chunks_left: @max_chunks, bytes_left: @max_metadata, warnings: [], complete: true}
    {body, trailing, state} = container(rest, size, state)
    {chunks, state} = scan(body, 12, :top, state, [])
    summarize(chunks, size, trailing, state)
  end

  def parse(file), do: {:error, file}

  defp container(_, size, state) when size < 4,
    do: {<<>>, 0, incomplete(state, :invalid_riff_size)}

  defp container(rest, size, state) do
    expected = size - 4
    available = min(expected, byte_size(rest))
    <<body::binary-size(available), trailing::binary>> = rest
    state = if expected > available, do: incomplete(state, :truncated_riff), else: state
    state = if rem(size, 2) != 0, do: warn(state, :odd_riff_size), else: state
    state = if trailing != <<>>, do: warn(state, :trailing_data), else: state
    {body, byte_size(trailing), state}
  end

  defp scan(<<>>, _, _, state, acc), do: {Enum.reverse(acc), state}

  defp scan(_, offset, _, %{chunks_left: 0} = state, acc),
    do: {Enum.reverse(acc), incomplete(state, {:chunk_limit_reached, offset})}

  defp scan(<<type::binary-size(4), length::little-32, tail::binary>>, offset, scope, state, acc) do
    {payload, rest, padding, status} = RIFFChunk.extent(tail, length)
    chunk = %{type: :binary.copy(type), offset: offset, data_offset: offset + 8, length: length}
    state = %{state | chunks_left: state.chunks_left - 1}

    if status == :truncated_chunk do
      chunk = Map.merge(chunk, %{truncated: true, available_length: byte_size(payload)})
      {Enum.reverse([chunk | acc]), incomplete(state, {:truncated_chunk, type, offset})}
    else
      {chunk, state} = decode_chunk(chunk, payload, scope, state)
      continue(rest, padding, status, chunk, scope, state, acc)
    end
  end

  defp scan(_, offset, _, state, acc),
    do: {Enum.reverse(acc), incomplete(state, {:truncated_chunk_header, offset})}

  defp continue(_, _, :missing_chunk_padding, chunk, _, state, acc),
    do: {Enum.reverse([chunk | acc]), incomplete(state, {:missing_padding, chunk.offset})}

  defp continue(rest, nil, :complete, chunk, scope, state, acc),
    do: scan(rest, chunk.data_offset + chunk.length, scope, state, [chunk | acc])

  defp continue(rest, padding, :complete, chunk, scope, state, acc) do
    state = if padding == 0, do: state, else: warn(state, {:nonzero_padding, chunk.offset})
    chunk = Map.put(chunk, :padding, padding)
    scan(rest, chunk.data_offset + chunk.length + 1, scope, state, [chunk | acc])
  end

  defp decode_chunk(%{type: "ANMF"} = chunk, data, :top, state) do
    case frame_header(data) do
      {:ok, frame, body} ->
        {children, state} = scan(body, chunk.data_offset + 16, :frame, state, [])

        frame =
          Map.merge(frame, %{
            chunks: children,
            encoding: encoding(children),
            has_alpha: alpha?(children)
          })

        state = validate_frame(frame, chunk.offset, state)
        {Map.put(chunk, :decoded, frame), reserved_warning(frame, chunk.offset, state)}

      :error ->
        {chunk, warn(state, {:invalid_chunk_header, chunk.type, chunk.offset})}
    end
  end

  defp decode_chunk(%{type: type} = chunk, data, :top, state) when type in @profiles do
    case capture(chunk, data, state) do
      {%{data: raw} = chunk, state} ->
        decoded = decode_profile(type, raw)

        state =
          case decoded do
            {:error, reason} -> warn(state, {:invalid_profile, type, chunk.offset, reason})
            _ -> state
          end

        {Map.put(chunk, :decoded, decoded), state}

      other ->
        other
    end
  end

  defp decode_chunk(%{type: type} = chunk, data, scope, state)
       when type in @bitstreams or type == "ALPH" or
              (scope == :top and type in ["VP8X", "ANIM"]) do
    case header(type, data) do
      {:ok, decoded} ->
        state = header_warnings(type, decoded, chunk.offset, state)
        {Map.put(chunk, :decoded, decoded), state}

      :error ->
        {chunk, warn(state, {:invalid_chunk_header, type, chunk.offset})}
    end
  end

  # Frame payloads never recursively interpret ANMF or top-level-only chunks.
  defp decode_chunk(chunk, data, scope, state) do
    state =
      if scope == :frame and chunk.type in (@profiles ++ ["ANMF", "ANIM", "VP8X"]),
        do: warn(state, {:unexpected_frame_chunk, chunk.type, chunk.offset}),
        else: state

    capture(chunk, data, state)
  end

  defp capture(chunk, data, state) when byte_size(data) <= state.bytes_left,
    do:
      {Map.put(chunk, :data, :binary.copy(data)),
       %{state | bytes_left: state.bytes_left - byte_size(data)}}

  defp capture(chunk, _, state),
    do:
      {Map.put(chunk, :metadata_omitted, true),
       warn(state, {:metadata_limit_reached, chunk.type, chunk.offset})}

  defp decode_profile("ICCP", data), do: ICC.parse(data)
  defp decode_profile("EXIF", data), do: Exif.parse(data)
  defp decode_profile("XMP ", data), do: data

  defp header("VP8X", <<flags, reserved::little-24, w::little-24, h::little-24>>) do
    {:ok,
     %{
       width: w + 1,
       height: h + 1,
       flags: flags,
       reserved: (flags &&& 0xC1) ||| reserved <<< 8,
       icc_profile: (flags &&& 0x20) != 0,
       alpha: (flags &&& 0x10) != 0,
       exif: (flags &&& 0x08) != 0,
       xmp: (flags &&& 0x04) != 0,
       animation: (flags &&& 0x02) != 0
     }}
  end

  defp header("VP8 ", <<tag::little-24, 0x9D, 0x01, 0x2A, w::little-16, h::little-16, _::binary>>)
       when (tag &&& 1) == 0 and (w &&& 0x3FFF) > 0 and (h &&& 0x3FFF) > 0 do
    {:ok,
     %{
       encoding: :lossy,
       width: w &&& 0x3FFF,
       height: h &&& 0x3FFF,
       horizontal_scale: w >>> 14,
       vertical_scale: h >>> 14,
       version: tag >>> 1 &&& 7,
       show_frame: (tag &&& 0x10) != 0,
       first_partition_size: tag >>> 5,
       key_frame: true
     }}
  end

  defp header("VP8L", <<0x2F, bits::little-32, _::binary>>) do
    {:ok,
     %{
       encoding: :lossless,
       width: (bits &&& 0x3FFF) + 1,
       height: (bits >>> 14 &&& 0x3FFF) + 1,
       alpha_hint: (bits >>> 28 &&& 1) == 1,
       version: bits >>> 29,
       reserved: bits >>> 29
     }}
  end

  defp header("ALPH", <<reserved::2, preprocessing::2, filter::2, compression::2, data::binary>>) do
    {:ok,
     %{
       reserved: reserved,
       preprocessing: preprocessing,
       filter: filter,
       compression: compression,
       data_bytes: byte_size(data)
     }}
  end

  defp header("ANIM", <<b, g, r, a, loop_count::little-16>>) do
    {:ok,
     %{
       background_color: %{red: r, green: g, blue: b, alpha: a},
       loop_count: loop_count,
       infinite_loop: loop_count == 0
     }}
  end

  defp header(_, _), do: :error

  defp frame_header(
         <<x::little-24, y::little-24, w::little-24, h::little-24, duration::little-24,
           reserved::6, no_blend::1, dispose::1, body::binary>>
       ) do
    {:ok,
     %{
       x_offset: x * 2,
       y_offset: y * 2,
       width: w + 1,
       height: h + 1,
       duration_ms: duration,
       reserved: reserved,
       blend: if(no_blend == 0, do: :alpha_blend, else: :replace),
       dispose: if(dispose == 0, do: :none, else: :background)
     }, body}
  end

  defp frame_header(_), do: :error

  defp header_warnings(type, decoded, offset, state) do
    state = reserved_warning(decoded, offset, state)

    case {type, decoded} do
      {"VP8 ", %{version: version}} when version > 3 ->
        warn(state, {:unknown_vp8_version, offset, version})

      {"ALPH", %{compression: compression, preprocessing: preprocessing}}
      when compression > 1 or preprocessing > 1 ->
        warn(state, {:unknown_alpha_method, offset})

      _ ->
        state
    end
  end

  defp reserved_warning(%{reserved: n}, offset, state) when n != 0,
    do: warn(state, {:nonzero_reserved_bits, offset})

  defp reserved_warning(_, _, state), do: state

  defp decoded(chunks, types) do
    for %{type: type, decoded: value} <- chunks, type in types, do: value
  end

  defp encoding(chunks) do
    encodings =
      decoded(chunks, @bitstreams ++ ["ANMF"])
      |> Enum.map(& &1.encoding)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case encodings do
      [] -> nil
      [one] -> one
      _ -> :mixed
    end
  end

  defp alpha?(chunks) do
    Enum.any?(chunks, fn
      %{type: "ALPH", decoded: _} -> true
      %{type: "VP8L", decoded: %{alpha_hint: true}} -> true
      %{type: "VP8X", decoded: %{alpha: true}} -> true
      %{type: "ANMF", decoded: %{has_alpha: true}} -> true
      _ -> false
    end)
  end

  defp validate_frame(frame, offset, state) do
    case decoded(frame.chunks, @bitstreams) do
      [%{width: w, height: h}] when w == frame.width and h == frame.height -> state
      [_] -> warn(state, {:frame_dimension_mismatch, offset})
      [] -> warn(state, {:missing_frame_bitstream, offset})
      _ -> warn(state, {:multiple_frame_bitstreams, offset})
    end
  end

  defp summarize(chunks, size, trailing, state) do
    canvas = List.first(decoded(chunks, ["VP8X"]))
    image = List.first(decoded(chunks, @bitstreams))
    dimensions = canvas || image || %{}
    frames = decoded(chunks, ["ANMF"])
    animation_header = List.first(decoded(chunks, ["ANIM"]))
    state = validate_canvas(canvas, image, frames, state)
    state = validate_features(canvas, chunks, state)

    intrinsics = %{
      riff_size: size,
      trailing_bytes: trailing,
      scan_complete: state.complete,
      chunks: chunks,
      canvas: canvas,
      encoding: encoding(chunks),
      has_alpha: alpha?(chunks),
      animation: animation_header,
      animated: frames != [] or animation_header != nil or (canvas != nil and canvas.animation),
      frames: frames,
      frame_count: length(frames),
      duration_ms: Enum.sum(Enum.map(frames, & &1.duration_ms)),
      icc_profiles: profiles(chunks, "ICCP"),
      exif: profiles(chunks, "EXIF"),
      xmp: profiles(chunks, "XMP "),
      warnings: Enum.reverse(state.warnings)
    }

    %Image{
      format: :webp,
      width_px: dimensions[:width],
      height_px: dimensions[:height],
      intrinsics: intrinsics
    }
  end

  defp profiles(chunks, type) do
    for %{type: ^type, data: data, decoded: decoded, offset: offset} <- chunks,
        do: %{data: data, decoded: decoded, offset: offset}
  end

  defp validate_features(_, _, %{complete: false} = state), do: state

  defp validate_features(canvas, chunks, state) do
    types = MapSet.new(chunks, & &1.type)
    animated = MapSet.member?(types, "ANMF")
    has_header = MapSet.member?(types, "ANIM")

    state =
      if animated != has_header, do: warn(state, :incomplete_animation_structure), else: state

    compare_flags(canvas, types, animated or has_header, state)
  end

  defp compare_flags(nil, _, true, state), do: warn(state, :animation_without_canvas)
  defp compare_flags(nil, _, false, state), do: state

  defp compare_flags(canvas, types, _, state) do
    required = [icc_profile: "ICCP", exif: "EXIF", xmp: "XMP ", animation: "ANIM"]

    Enum.reduce(required, state, fn {flag, type}, acc ->
      present = MapSet.member?(types, type)

      if Map.fetch!(canvas, flag) != present,
        do: warn(acc, {:feature_flag_mismatch, flag}),
        else: acc
    end)
  end

  defp validate_canvas(nil, _, _, state), do: state

  defp validate_canvas(canvas, image, frames, state) do
    state =
      if canvas.width * canvas.height > 0xFFFFFFFF,
        do: warn(state, :canvas_area_out_of_range),
        else: state

    state =
      if image && (image.width != canvas.width or image.height != canvas.height),
        do: warn(state, :canvas_dimension_mismatch),
        else: state

    Enum.reduce(frames, state, fn frame, acc ->
      if frame.x_offset + frame.width > canvas.width or
           frame.y_offset + frame.height > canvas.height,
         do: warn(acc, {:frame_outside_canvas, frame.x_offset, frame.y_offset}),
         else: acc
    end)
  end

  defp warn(state, warning), do: %{state | warnings: [warning | state.warnings]}
  defp incomplete(state, warning), do: warn(%{state | complete: false}, warning)
end
