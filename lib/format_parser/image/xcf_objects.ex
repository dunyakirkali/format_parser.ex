defmodule FormatParser.Image.XCFObjects do
  @moduledoc false
  alias FormatParser.Image.XCFBinary, as: B
  alias FormatParser.Image.XCFPaths
  alias FormatParser.Image.XCFProperties

  @doc "Follows bounded absolute object pointers; detects cycles and re-use."
  @spec read_all(binary(), list(non_neg_integer()), atom(), map(), non_neg_integer()) ::
          {list(map()), map()}
  def read_all(file, offsets, kind, state, depth) do
    {items, state} =
      Enum.reduce_while(offsets, {[], state}, fn
        _, {items, %{refs: 0} = state} ->
          {:halt, {items, warn(state, :reference_limit)}}

        offset, {items, state} ->
          {value, state} = object(file, offset, kind, %{state | refs: state.refs - 1}, depth)
          {:cont, {[value | items], state}}
      end)

    {Enum.reverse(items), state}
  end

  defp object(_, 0, _, state, _), do: {%{offset: 0, status: :absent}, state}

  defp object(file, offset, kind, state, depth) do
    cond do
      depth > 4 or state.objects == 0 ->
        failure(offset, kind, :object_limit, state)

      offset < state.floor or offset >= byte_size(file) ->
        failure(offset, kind, :invalid_offset, state)

      MapSet.member?(state.visited, offset) ->
        failure(offset, kind, :repeated_offset, state)

      true ->
        state = %{state | objects: state.objects - 1, visited: MapSet.put(state.visited, offset)}
        data = binary_part(file, offset, byte_size(file) - offset)
        parse_object(file, data, offset, kind, state, depth)
    end
  end

  defp parse_object(file, <<w::32, h::32, type::32, rest::binary>>, offset, :layer, state, depth) do
    fields = %{
      width: w,
      height: h,
      color_mode: B.enum([:rgb, :rgba, :gray, :graya, :indexed, :indexeda], type),
      color_mode_code: type
    }

    drawable(file, rest, offset, :layer, fields, state, depth)
  end

  defp parse_object(file, <<w::32, h::32, rest::binary>>, offset, :channel, state, depth),
    do: drawable(file, rest, offset, :channel, %{width: w, height: h}, state, depth)

  defp parse_object(file, data, offset, :effect, state, depth),
    do: effect(file, data, offset, state, depth)

  defp parse_object(file, data, offset, :path, state, _), do: path(file, data, offset, state)

  defp parse_object(_, _, offset, kind, state, _),
    do: failure(offset, kind, :truncated_object, state)

  defp drawable(file, data, offset, kind, fields, state, depth) do
    case B.string(data) do
      {:ok, name, rest} ->
        header_offset = byte_size(file) - byte_size(rest)
        {properties, rest, state} = XCFProperties.read(rest, header_offset, state)

        obj =
          Map.merge(
            properties,
            Map.merge(fields, %{
              offset: offset,
              kind: kind,
              name: name,
              status: if(properties.properties_complete, do: :ok, else: :partial)
            })
          )

        drawable_links(file, rest, obj, state, depth)

      _ ->
        failure(offset, kind, :invalid_name, state)
    end
  end

  defp drawable_links(file, data, %{properties_complete: true} = obj, state, depth) do
    with {:ok, hierarchy, rest} <- B.pointer(data, state.bits),
         {:ok, mask, rest} <- mask_pointer(rest, obj.kind, state.bits) do
      {hierarchy_info, state} = hierarchy(file, hierarchy, state)
      {mask_info, state} = optional_object(file, mask, :channel, state, depth + 1)
      {effects, state} = effects(file, rest, obj.kind, state, depth)

      {Map.merge(obj, %{
         hierarchy_offset: hierarchy,
         hierarchy: hierarchy_info,
         mask_offset: mask,
         mask: mask_info,
         effects: effects
       }), state}
    else
      _ ->
        {Map.put(obj, :status, :partial), warn(state, {:truncated_drawable_pointers, obj.offset})}
    end
  end

  defp drawable_links(_, _, obj, state, _), do: {obj, state}

  defp mask_pointer(data, :layer, bits), do: B.pointer(data, bits)
  defp mask_pointer(data, _, _), do: {:ok, 0, data}

  defp effects(file, data, kind, state, depth) do
    if (kind == :layer and state.version >= 20) or (kind == :channel and state.version >= 26) do
      case B.pointers(data, state.bits, 512) do
        {:ok, offsets, _} ->
          read_all(file, offsets, :effect, state, depth + 1)

        {:error, offsets} ->
          read_all(file, offsets, :effect, warn(state, :invalid_effect_directory), depth + 1)
      end
    else
      {[], state}
    end
  end

  defp effect(file, data, offset, state, depth) do
    count = if state.version >= 22, do: 4, else: 3

    case B.repeat(data, count, &B.string/1) do
      {:ok, [name, icon, operation | versions], rest} ->
        {properties, rest, state} =
          XCFProperties.read(rest, byte_size(file) - byte_size(rest), state)

        obj =
          Map.merge(properties, %{
            offset: offset,
            kind: :effect,
            name: name,
            icon: icon,
            operation: operation,
            operation_version: List.first(versions),
            status: if(properties.properties_complete, do: :ok, else: :partial)
          })

        effect_mask(file, rest, obj, state, depth)

      _ ->
        failure(offset, :effect, :invalid_effect, state)
    end
  end

  defp effect_mask(file, data, obj, state, depth) do
    case B.pointer(data, state.bits) do
      {:ok, offset, _} ->
        {mask, state} = optional_object(file, offset, :channel, state, depth + 1)
        {Map.merge(obj, %{mask_offset: offset, mask: mask}), state}

      _ ->
        {Map.put(obj, :status, :partial), warn(state, :truncated_effect_mask)}
    end
  end

  defp path(_file, data, offset, state) do
    with {:ok, name, <<size::32, payload::binary-size(size), _::binary>>} <- B.string(data),
         true <- size <= 2 * 1024 * 1024 and size <= state.bytes do
      # The string length is read from the wire, including its terminating NUL.
      <<name_size::32, _::binary>> = data
      start = offset + 8 + name_size
      {props, rest, state} = XCFProperties.read(payload, start, state)
      obj = Map.merge(props, %{offset: offset, kind: :path, name: name, size: size, status: :ok})

      case XCFPaths.strokes(rest) do
        {:ok, strokes, <<>>} ->
          {Map.put(obj, :strokes, strokes),
           %{state | bytes: max(0, state.bytes - byte_size(rest))}}

        _ ->
          {Map.merge(obj, %{status: :partial, raw_strokes: rest}),
           warn(%{state | bytes: max(0, state.bytes - byte_size(rest))}, :invalid_path_strokes)}
      end
    else
      _ -> failure(offset, :path, :invalid_path, state)
    end
  end

  defp optional_object(_, 0, _, state, _), do: {nil, state}

  defp optional_object(file, offset, kind, state, depth),
    do: object(file, offset, kind, state, depth)

  defp hierarchy(_, 0, state), do: {nil, state}

  defp hierarchy(file, offset, state) do
    case at(file, offset, state.floor) do
      <<w::32, h::32, bpp::32, data::binary>> ->
        case B.pointers(data, state.bits, 64) do
          {:ok, levels, _} ->
            hierarchy_level(
              file,
              %{offset: offset, width: w, height: h, bytes_per_pixel: bpp, level_offsets: levels},
              state
            )

          {:error, levels} ->
            {%{
               offset: offset,
               width: w,
               height: h,
               bytes_per_pixel: bpp,
               level_offsets: levels,
               status: :partial
             }, warn(state, :invalid_hierarchy_levels)}
        end

      _ ->
        {%{offset: offset, status: :invalid}, warn(state, :invalid_hierarchy)}
    end
  end

  defp hierarchy_level(file, %{level_offsets: [level | _]} = hierarchy, state) do
    case at(file, level, state.floor) do
      <<w::32, h::32, rest::binary>> ->
        count = div(w + 63, 64) * div(h + 63, 64)
        limit = min(state.tiles, min(count, 4096))

        {offsets, complete} =
          case B.pointers(rest, state.bits, limit) do
            {:ok, pointers, _} -> {pointers, true}
            {:error, pointers} -> {pointers, false}
          end

        info = %{
          offset: level,
          width: w,
          height: h,
          expected_tile_count: count,
          tile_offsets: offsets,
          complete: complete,
          invalid_offset_count: Enum.count(offsets, &(&1 < state.floor or &1 >= byte_size(file)))
        }

        state = %{state | tiles: state.tiles - length(offsets)}
        state = tile_warning(state, info)
        {Map.put(hierarchy, :level, info), state}

      _ ->
        {hierarchy, warn(state, :invalid_level)}
    end
  end

  defp hierarchy_level(_, hierarchy, state), do: {hierarchy, state}

  defp tile_warning(state, %{complete: false}),
    do: warn(state, :tile_directory_truncated_or_limited)

  defp tile_warning(state, %{expected_tile_count: expected, tile_offsets: offsets})
       when length(offsets) != expected,
       do: warn(state, :tile_count_mismatch)

  defp tile_warning(state, _), do: state

  defp at(file, offset, floor) when offset >= floor and offset < byte_size(file),
    do: binary_part(file, offset, byte_size(file) - offset)

  defp at(_, _, _), do: <<>>

  defp failure(offset, kind, reason, state),
    do: {%{offset: offset, kind: kind, status: reason}, warn(state, {reason, kind, offset})}

  defp warn(state, warning), do: %{state | warnings: [warning | state.warnings]}
end
