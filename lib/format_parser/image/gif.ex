defmodule FormatParser.Image.GIF do
  @moduledoc """
  Reads GIF87a/GIF89a logical screen, color tables, image descriptors and
  standard extensions. Image data is skipped by sub-block length, not decoded.
  Graphic control extensions are scoped to the next image or plain-text block.
  """
  import Bitwise
  alias FormatParser.Image
  alias FormatParser.Metadata.ICC

  @max_blocks 10_000
  @max_subblocks 250_000
  @max_metadata 16 * 1024 * 1024
  @xmp_trailer IO.iodata_to_binary([<<1>>, Enum.to_list(255..0//-1)])

  @doc "Reads a GIF binary and its metadata."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(
        <<"GIF", version::binary-size(3), w::little-16, h::little-16, global::1, resolution::3,
          sorted::1, table_size::3, background, aspect, rest::binary>>
      )
      when version in ["87a", "89a"] do
    screen = %{
      width: w,
      height: h,
      global_color_table_present: global == 1,
      color_resolution_bits: resolution + 1,
      global_color_table_sorted: sorted == 1,
      global_color_table_size_code: table_size,
      background_color_index: background,
      pixel_aspect_ratio_byte: aspect,
      pixel_aspect_ratio: if(aspect == 0, do: nil, else: {aspect + 15, 64})
    }

    state = %{
      screen: screen,
      global_palette: nil,
      pending: nil,
      warnings: [],
      blocks_left: @max_blocks,
      subblocks_left: @max_subblocks,
      bytes_left: @max_metadata,
      complete: true,
      trailer: false,
      trailing_bytes: 0
    }

    case palette(rest, global, table_size) do
      {:ok, colors, remaining} ->
        state = %{state | global_palette: colors}
        state = validate_screen(state)
        offset = 13 + byte_size(rest) - byte_size(remaining)
        {blocks, state} = scan(remaining, offset, state, [])
        summarize(version, blocks, state)

      :error ->
        summarize(version, [], incomplete(state, :truncated_global_color_table))
    end
  end

  def parse(file), do: {:error, file}

  defp palette(data, 0, _), do: {:ok, nil, data}

  defp palette(data, 1, size) do
    bytes = (2 <<< size) * 3

    case data do
      <<table::binary-size(bytes), rest::binary>> ->
        colors = for <<r, g, b <- table>>, do: {r, g, b}
        {:ok, colors, rest}

      _ ->
        :error
    end
  end

  defp scan(<<0x3B, rest::binary>>, offset, state, acc) do
    state = %{state | trailer: true, trailing_bytes: byte_size(rest)}
    state = if rest == <<>>, do: state, else: warn(state, :trailing_data)
    state = if state.pending, do: warn(state, :unused_graphic_control), else: state
    {Enum.reverse([%{type: :trailer, offset: offset, length: 1} | acc]), state}
  end

  defp scan(<<>>, _, state, acc),
    do: {Enum.reverse(acc), incomplete(state, :missing_trailer)}

  defp scan(_, offset, %{blocks_left: 0} = state, acc),
    do: {Enum.reverse(acc), incomplete(state, {:block_limit_reached, offset})}

  defp scan(data, offset, state, acc) do
    state = %{state | blocks_left: state.blocks_left - 1}

    case block(data, offset, state) do
      {:ok, decoded, remaining, state} ->
        length = byte_size(data) - byte_size(remaining)
        decoded = Map.merge(decoded, %{offset: offset, length: length})
        scan(remaining, offset + length, state, [decoded | acc])

      {:stop, reason, state} ->
        {Enum.reverse(acc), incomplete(state, {reason, offset})}
    end
  end

  defp block(
         <<0x2C, x::little-16, y::little-16, w::little-16, h::little-16, local::1, interlaced::1,
           sorted::1, reserved::2, size::3, rest::binary>>,
         offset,
         state
       ) do
    frame = %{
      type: :image,
      left: x,
      top: y,
      width: w,
      height: h,
      local_color_table_present: local == 1,
      local_color_table_sorted: sorted == 1,
      local_color_table_size_code: size,
      interlaced: interlaced == 1,
      reserved: reserved,
      graphic_control: state.pending,
      delay_ms: delay(state.pending)
    }

    state = %{state | pending: nil}
    state = validate_frame(frame, offset, state)

    with {:ok, colors, data} <- palette(rest, local, size),
         <<code_size, body::binary>> <- data do
      {details, remaining, state} = subblocks(body, :image, state)
      active = colors || state.global_palette
      data_offset = offset + 11 + byte_size(rest) - byte_size(data)

      frame =
        Map.merge(frame, %{
          local_color_table: colors,
          active_color_count: count_colors(active),
          lzw_minimum_code_size: code_size,
          image_data_offset: data_offset,
          image_data: details
        })

      state =
        if code_size in 2..8, do: state, else: warn(state, {:invalid_lzw_code_size, offset})

      state = validate_transparency(frame.graphic_control, active, offset, state)
      {:ok, frame, remaining, state}
    else
      _ ->
        {:ok, frame, <<>>, incomplete(state, {:truncated_image_header_or_palette, offset})}
    end
  end

  defp block(<<0x2C, _::binary>>, _, state), do: {:stop, :truncated_image_descriptor, state}

  defp block(<<0x21, label, rest::binary>>, offset, state),
    do: extension(label, rest, offset, state)

  defp block(<<0x21>>, _, state), do: {:stop, :truncated_extension_label, state}
  defp block(<<marker, _::binary>>, _, state), do: {:stop, {:unknown_block_marker, marker}, state}

  defp extension(
         0xF9,
         <<4, reserved::3, disposal::3, input::1, transparent::1, delay::little-16, index, 0,
           rest::binary>>,
         offset,
         state
       ) do
    control = %{
      disposal_method: disposal,
      disposal: disposal_name(disposal),
      user_input: input == 1,
      transparent_color_flag: transparent == 1,
      color_index: index,
      transparent_color_index: if(transparent == 1, do: index, else: nil),
      delay_centiseconds: delay,
      delay_ms: delay * 10,
      reserved: reserved,
      offset: offset
    }

    state = if state.pending, do: warn(state, {:replaced_graphic_control, offset}), else: state
    state = if reserved != 0, do: warn(state, {:nonzero_reserved_bits, offset}), else: state
    state = if disposal > 3, do: warn(state, {:reserved_disposal_method, offset}), else: state

    {:ok, %{type: :graphic_control, label: 0xF9, control: control}, rest,
     %{state | pending: control}}
  end

  defp extension(0xF9, data, offset, state) do
    {details, rest, state} = subblocks(data, :metadata, state)

    {:ok, Map.merge(details, %{type: :graphic_control, label: 0xF9}), rest,
     warn(%{state | pending: nil}, {:invalid_graphic_control, offset})}
  end

  defp extension(0x01, data, offset, state) do
    {header, details, rest, state} = extension_header(data, :plain_text, state)

    text =
      Map.merge(details, %{
        type: :plain_text,
        label: 0x01,
        header: header,
        graphic_control: state.pending,
        delay_ms: delay(state.pending)
      })

    state = %{state | pending: nil}

    case header do
      <<x::little-16, y::little-16, w::little-16, h::little-16, cw, ch, fg, bg>> ->
        grid = %{
          left: x,
          top: y,
          width: w,
          height: h,
          cell_width: cw,
          cell_height: ch,
          foreground_color_index: fg,
          background_color_index: bg
        }

        {:ok, Map.put(text, :grid, grid), rest, state}

      _ ->
        {:ok, text, rest, warn(state, {:invalid_plain_text_header, offset})}
    end
  end

  defp extension(0xFF, data, offset, state) do
    {header, details, rest, state} = extension_header(data, :application, state)
    app = Map.merge(details, %{type: :application, label: 0xFF, header: header})

    case header do
      <<identifier::binary-size(8), authentication::binary-size(3)>> ->
        app = Map.merge(app, %{identifier: identifier, authentication_code: authentication})
        {app, state} = application(app, header, offset, state)
        {:ok, app, rest, state}

      _ ->
        {:ok, app, rest, warn(state, {:invalid_application_header, offset})}
    end
  end

  defp extension(label, data, _, state) do
    {details, rest, state} = subblocks(data, :metadata, state)
    type = if label == 0xFE, do: :comment, else: :unknown_extension
    {:ok, Map.merge(details, %{type: type, label: label}), rest, state}
  end

  defp extension_header(<<0, rest::binary>>, _, state),
    do:
      {<<>>, %{complete: true, data: <<>>, subblocks: [], subblock_count: 0, payload_bytes: 0},
       rest, state}

  defp extension_header(<<size, header::binary-size(size), data::binary>>, kind, state) do
    mode = if kind == :application and header == "XMP DataXMP", do: :wire, else: :metadata
    {details, rest, state} = subblocks(data, mode, state)
    {:binary.copy(header), details, rest, state}
  end

  defp extension_header(_, _, state),
    do: {<<>>, %{complete: false}, <<>>, incomplete(state, :truncated_extension_header)}

  defp application(%{subblocks: blocks} = app, header, _, state)
       when header in ["NETSCAPE2.0", "ANIMEXTS1.0"] do
    loops = for <<1, count::little-16>> <- blocks, do: count
    buffers = for <<2, size::little-32>> <- blocks, do: size
    {Map.merge(app, %{loop_counts: loops, buffering_sizes: buffers}), state}
  end

  defp application(%{complete: true, data: data} = app, "ICCRGBG1012", offset, state) do
    result = ICC.parse(data)

    state =
      if match?({:error, _}, result), do: warn(state, {:invalid_icc_profile, offset}), else: state

    {Map.put(app, :icc, result), state}
  end

  defp application(%{complete: true, data: data} = app, "XMP DataXMP", offset, state) do
    trailer_size = byte_size(@xmp_trailer)
    packet_size = byte_size(data) - trailer_size

    if packet_size >= 0 and binary_part(data, packet_size, trailer_size) == @xmp_trailer do
      {Map.put(app, :xmp, :binary.copy(binary_part(data, 0, packet_size))), state}
    else
      {app, warn(state, {:invalid_xmp_trailer, offset})}
    end
  end

  defp application(app, _, _, state), do: {app, state}

  defp subblocks(data, mode, state) do
    stats = %{subblock_count: 0, payload_bytes: 0, parts: [], omitted: false}
    read_subblocks(data, mode, stats, state)
  end

  defp read_subblocks(<<0, rest::binary>>, mode, stats, state),
    do: finish_subblocks(rest, mode, stats, state, true)

  defp read_subblocks(_, mode, stats, %{subblocks_left: 0} = state),
    do: finish_subblocks(<<>>, mode, stats, incomplete(state, :subblock_limit_reached), false)

  defp read_subblocks(<<size, data::binary-size(size), rest::binary>>, mode, stats, state) do
    state = %{state | subblocks_left: state.subblocks_left - 1}

    stats = %{
      stats
      | subblock_count: stats.subblock_count + 1,
        payload_bytes: stats.payload_bytes + size
    }

    {stats, state} = capture(data, size, mode, stats, state)
    read_subblocks(rest, mode, stats, state)
  end

  defp read_subblocks(_, mode, stats, state),
    do: finish_subblocks(<<>>, mode, stats, incomplete(state, :truncated_subblocks), false)

  defp capture(_, _, :image, stats, state), do: {stats, state}
  defp capture(_, _, _, %{omitted: true} = stats, state), do: {stats, state}

  defp capture(data, size, mode, stats, state) do
    bytes = if mode == :wire, do: size + 1, else: size

    if bytes <= state.bytes_left do
      part = if mode == :wire, do: <<size, data::binary>>, else: :binary.copy(data)
      {%{stats | parts: [part | stats.parts]}, %{state | bytes_left: state.bytes_left - bytes}}
    else
      {%{stats | parts: [], omitted: true}, warn(state, :metadata_limit_reached)}
    end
  end

  defp finish_subblocks(rest, mode, stats, state, complete) do
    result = %{
      subblock_count: stats.subblock_count,
      payload_bytes: stats.payload_bytes,
      complete: complete
    }

    result =
      cond do
        mode == :image ->
          result

        stats.omitted ->
          Map.put(result, :metadata_omitted, true)

        true ->
          parts = Enum.reverse(stats.parts)
          Map.merge(result, %{subblocks: parts, data: IO.iodata_to_binary(parts)})
      end

    {result, rest, state}
  end

  defp validate_screen(state) do
    state =
      if state.screen.width == 0 or state.screen.height == 0,
        do: warn(state, :invalid_screen_dimensions),
        else: state

    if state.global_palette &&
         state.screen.background_color_index >= length(state.global_palette),
       do: warn(state, :invalid_background_color_index),
       else: state
  end

  defp validate_transparency(%{transparent_color_index: index}, colors, offset, state)
       when is_integer(index) and is_list(colors) and index >= length(colors),
       do: warn(state, {:invalid_transparency_index, offset})

  defp validate_transparency(_, _, _, state), do: state

  defp validate_frame(frame, offset, state) do
    state =
      if frame.reserved != 0, do: warn(state, {:nonzero_reserved_bits, offset}), else: state

    state =
      if frame.width == 0 or frame.height == 0,
        do: warn(state, {:invalid_frame_dimensions, offset}),
        else: state

    if frame.left + frame.width > state.screen.width or
         frame.top + frame.height > state.screen.height,
       do: warn(state, {:frame_outside_screen, offset}),
       else: state
  end

  defp delay(nil), do: 0
  defp delay(control), do: control.delay_ms
  defp count_colors(nil), do: 0
  defp count_colors(colors), do: length(colors)
  defp disposal_name(0), do: :unspecified
  defp disposal_name(1), do: :do_not_dispose
  defp disposal_name(2), do: :restore_background
  defp disposal_name(3), do: :restore_previous
  defp disposal_name(_), do: :reserved

  defp summarize(version, blocks, state) do
    frames = blocks_of(blocks, :image)
    texts = blocks_of(blocks, :plain_text)
    comments = blocks_of(blocks, :comment)
    apps = blocks_of(blocks, :application)
    graphics = frames ++ texts
    loops = Enum.flat_map(apps, &Map.get(&1, :loop_counts, []))

    intrinsics = %{
      version: version,
      logical_screen: state.screen,
      global_color_table: state.global_palette,
      global_color_count: count_colors(state.global_palette),
      background_color: background_color(state),
      blocks: blocks,
      frames: frames,
      plain_text: texts,
      comments: comments,
      applications: apps,
      frame_count: length(frames),
      graphic_count: length(graphics),
      animated: length(graphics) > 1,
      duration_ms: Enum.sum(Enum.map(graphics, & &1.delay_ms)),
      has_transparency:
        Enum.any?(graphics, &match?(%{graphic_control: %{transparent_color_flag: true}}, &1)),
      loop_counts: loops,
      loop_count: List.first(loops),
      infinite_loop: List.first(loops) == 0,
      icc_profiles:
        for(
          %{icc: result, data: data, offset: offset} <- apps,
          do: %{data: data, decoded: result, offset: offset}
        ),
      xmp: for(%{xmp: packet, offset: offset} <- apps, do: %{data: packet, offset: offset}),
      scan_complete: state.complete and state.trailer,
      trailer_present: state.trailer,
      trailing_bytes: state.trailing_bytes,
      warnings: Enum.reverse(state.warnings)
    }

    %Image{
      format: :gif,
      width_px: state.screen.width,
      height_px: state.screen.height,
      intrinsics: intrinsics
    }
  end

  defp blocks_of(blocks, type), do: Enum.filter(blocks, &(&1.type == type))
  defp background_color(%{global_palette: nil}), do: nil

  defp background_color(state),
    do: Enum.at(state.global_palette, state.screen.background_color_index)

  defp warn(state, reason), do: %{state | warnings: [reason | state.warnings]}
  defp incomplete(state, reason), do: warn(%{state | complete: false}, reason)
end
