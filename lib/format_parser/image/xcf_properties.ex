defmodule FormatParser.Image.XCFProperties do
  @moduledoc false
  alias FormatParser.Image.XCFBinary, as: B
  alias FormatParser.Image.XCFPaths

  @names ~w(end colormap active_layer active_channel selection floating_selection opacity mode visible linked
            lock_alpha apply_mask edit_mask show_mask show_masked offsets color compression guides resolution
            tattoo parasites unit paths user_unit vectors text_layer_flags old_sample_points lock_content group_item
            item_path group_item_flags lock_position float_opacity color_tag composite_mode composite_space blend_space
            float_color sample_points item_set item_set_item lock_visibility selected_path filter_region filter_argument
            filter_clip vector_layer link_layer transform)a
  @flags [2, 3, 4, 29, 43]
  @booleans [8, 9, 10, 11, 12, 13, 14, 28, 32, 42, 46]
  @integers [6, 20, 26, 31, 41]
  @max_property 2 * 1024 * 1024
  @mode_legacy ~w(normal dissolve behind multiply screen overlay difference addition subtract darken_only lighten_only hue saturation color value divide dodge burn hard_light soft_light grain_extract grain_merge color_erase)a
  @mode_current ~w(overlay lch_hue lch_chroma lch_color lch_lightness normal behind multiply screen difference addition subtract darken_only lighten_only hue saturation color value divide dodge burn hard_light soft_light grain_extract grain_merge vivid_light pin_light linear_light hard_mix exclusion linear_burn luma_darken_only luma_lighten_only luminance color_erase erase merge split pass_through)a

  @doc "Reads a property list with a shared byte and record budget."
  @spec read(binary(), non_neg_integer(), map()) :: {map(), binary(), map()}
  def read(data, offset, state), do: read(data, offset, state, [])

  defp read(<<0::32, 0::32, rest::binary>>, _, state, acc),
    do: {result(acc, true), rest, state}

  defp read(_, _, %{records: 0} = state, acc),
    do: {result(acc, false), <<>>, warn(state, :property_count_limit)}

  defp read(<<id::32, declared::32, rest::binary>>, offset, state, acc) when id != 0 do
    size = payload_size(id, declared, rest, state.version)

    case rest do
      <<value::binary-size(size), tail::binary>> ->
        prop = %{
          id: id,
          name: B.enum(@names, id),
          declared_size: declared,
          size: size,
          offset: offset + 8
        }

        {prop, state} = property(prop, value, state)

        state =
          if size != declared, do: warn(state, {:corrected_property_length, id}), else: state

        read(tail, offset + 8 + size, %{state | records: state.records - 1}, [prop | acc])

      _ ->
        {result(acc, false), <<>>, warn(state, {:truncated_property, id})}
    end
  end

  defp read(_, _, state, acc), do: {result(acc, false), <<>>, warn(state, :truncated_properties)}

  defp result(acc, complete) do
    properties = Enum.reverse(acc)

    values =
      Map.new(for %{name: name, status: :decoded, value: value} <- properties, do: {name, value})

    %{properties: properties, values: values, properties_complete: complete}
  end

  defp payload_size(1, declared, <<count::32, _::binary>>, version)
       when count <= 256 and version > 0 and declared == count + 4,
       do: count * 3 + 4

  defp payload_size(5, 4, _, version) when version >= 11, do: 8
  # GIMP versions with link layers may omit the four-byte string length
  # from the property size, even though it is present in the payload.
  defp payload_size(48, declared, <<_flags::32, n::32, _::binary>>, version)
       when version >= 25 and n > 0 and n <= 65_536 and declared == n + 12,
       do: declared + 4

  defp payload_size(_, declared, _, _), do: declared

  defp property(prop, value, state)
       when byte_size(value) > @max_property or byte_size(value) > state.bytes do
    {Map.merge(prop, %{status: :size_limit, value: nil}),
     warn(state, {:property_size_limit, prop.id})}
  end

  defp property(prop, value, state) do
    {status, parsed} =
      case decode(prop.id, value, state.version) do
        nil -> {:opaque, value}
        decoded -> {:decoded, decoded}
      end

    {Map.merge(prop, %{status: status, value: parsed}),
     %{state | bytes: state.bytes - byte_size(value)}}
  end

  defp decode(id, <<>>, _) when id in @flags, do: true
  defp decode(id, <<n::32>>, _) when id in @booleans, do: n != 0
  defp decode(id, <<n::32>>, _) when id in @integers, do: n

  defp decode(1, <<n::32, colors::binary>>, _) when n <= 256 and byte_size(colors) == n * 3,
    do: for(<<r, g, b <- colors>>, do: [r, g, b])

  defp decode(5, <<n::32>>, version) when version < 11, do: n
  defp decode(5, <<n::64>>, version) when version >= 11, do: n

  defp decode(7, <<n::32>>, _) when n < 23,
    do: %{code: n, mode: B.enum(@mode_legacy, n), legacy: true}

  defp decode(7, <<n::32>>, _), do: %{code: n, mode: B.enum(@mode_current, n - 23), legacy: false}
  defp decode(15, <<x::signed-32, y::signed-32>>, _), do: %{x: x, y: y}
  defp decode(16, <<r, g, b>>, _), do: [r, g, b]
  defp decode(17, <<n>>, _), do: B.enum([:none, :rle, :zlib, :fractal], n)

  defp decode(18, data, _) when rem(byte_size(data), 5) == 0 and byte_size(data) <= 4096 * 5,
    do:
      for(<<coord::signed-32, orientation <- data>>,
        do: %{
          coordinate: coord,
          orientation: B.enum([:unknown, :horizontal, :vertical], orientation)
        }
      )

  defp decode(19, <<x::binary-size(4), y::binary-size(4)>>, _),
    do: %{x_ppi: B.float(x), y_ppi: B.float(y)}

  defp decode(21, data, _), do: parasites(data, [], 4096)
  defp decode(22, <<n::32>>, _), do: B.enum([:pixels, :inches, :millimeters, :points, :picas], n)
  defp decode(id, data, _) when id in [23, 25], do: XCFPaths.legacy(id, data)

  defp decode(24, <<factor::binary-size(4), digits::32, rest::binary>>, version),
    do: unit(factor, digits, rest, version)

  defp decode(27, data, _) when rem(byte_size(data), 8) == 0 and byte_size(data) <= 4096 * 8,
    do: for(<<x::32, y::32 <- data>>, do: %{x: x, y: y})

  defp decode(30, data, _) when rem(byte_size(data), 4) == 0 and byte_size(data) <= 4096 * 4,
    do: for(<<n::32 <- data>>, do: n)

  defp decode(33, <<n::binary-size(4)>>, _), do: B.float(n)

  defp decode(34, <<n::32>>, _),
    do: B.enum(~w(none blue green yellow orange brown red violet gray)a, n)

  defp decode(35, <<n::signed-32>>, _),
    do: %{
      code: n,
      mode: B.enum([:auto, :union, :clip_backdrop, :clip_layer, :intersection], abs(n)),
      automatic: n <= 0
    }

  defp decode(id, <<n::signed-32>>, _) when id in [36, 37],
    do: %{
      code: n,
      space: B.enum([:auto, :rgb_linear, :rgb_profile, :lab, :rgb_perceptual], abs(n)),
      automatic: n <= 0
    }

  defp decode(38, <<r::binary-size(4), g::binary-size(4), b::binary-size(4)>>, _),
    do: Enum.map([r, g, b], &B.float/1)

  defp decode(39, data, _) when rem(byte_size(data), 20) == 0 and byte_size(data) <= 4096 * 20,
    do:
      for(<<x::32, y::32, mode::32, a::32, b::32 <- data>>,
        do: %{
          x: x,
          y: y,
          pick_mode: B.enum(~w(pixel rgb_percent rgb grayscale hsv lch lab cmyk xyy yuv)a, mode),
          padding: [a, b]
        }
      )

  defp decode(40, <<item::32, method::32, rest::binary>>, _) do
    case B.string(rest) do
      {:ok, label, <<>>} ->
        %{
          item_type: B.enum([:layers, :channels, :paths], item),
          method:
            if(method == 0xFFFFFFFF, do: :named_set, else: B.enum([:text, :regex, :glob], method)),
          label: label
        }

      _ ->
        nil
    end
  end

  defp decode(44, <<n::32>>, _), do: B.enum([:selection, :drawable], n)
  defp decode(45, data, _), do: filter_argument(data)

  defp decode(47, <<modified::32, tattoo::32, filled::32, stroked::32, rest::binary>>, _),
    do: %{
      modified: modified != 0,
      tattoo: tattoo,
      filled: filled != 0,
      stroked: stroked != 0,
      options: vector_options(rest)
    }

  defp decode(48, <<flags::32, rest::binary>>, _) do
    case B.string(rest) do
      {:ok, path, <<w::32, h::32>>} -> %{flags: flags, path: path, width: w, height: h}
      _ -> nil
    end
  end

  defp decode(49, <<x::signed-32, y::signed-32, mode::32, matrix::binary-size(36)>>, _),
    do: %{
      x: x,
      y: y,
      interpolation: B.enum([:none, :linear, :cubic, :nohalo, :lohalo], mode),
      matrix: for(<<n::binary-size(4) <- matrix>>, do: B.float(n))
    }

  defp decode(_, _, _), do: nil

  defp parasites(<<>>, acc, _), do: Enum.reverse(acc)

  defp parasites(data, acc, left) when left > 0 do
    case XCFPaths.parasite(data) do
      {:ok, value, tail} -> parasites(tail, [value | acc], left - 1)
      _ -> nil
    end
  end

  defp parasites(_, _, _), do: nil

  defp unit(factor, digits, data, version) do
    case B.repeat(data, if(version >= 21, do: 3, else: 5), &B.string/1) do
      {:ok, names, <<>>} ->
        %{
          factor: B.float(factor),
          digits: digits,
          names:
            Map.new(Enum.zip([:identifier, :symbol, :abbreviation, :singular, :plural], names))
        }

      _ ->
        nil
    end
  end

  defp filter_argument(data) do
    case B.string(data) do
      {:ok, name, <<type::32, value::binary>>} ->
        %{
          name: name,
          type: B.enum(~w(unknown int bool float string enum config uint color gradient)a, type),
          type_code: type,
          value: argument_value(type, value)
        }

      _ ->
        nil
    end
  end

  defp argument_value(type, <<n::signed-32>>) when type in [1, 5], do: n
  defp argument_value(2, <<n::32>>), do: n != 0
  defp argument_value(3, <<n::binary-size(4)>>), do: B.float(n)
  defp argument_value(7, <<n::32>>), do: n

  defp argument_value(type, data) when type in [4, 6] do
    case B.string(data) do
      {:ok, value, <<>>} -> value
      _ -> data
    end
  end

  defp argument_value(8, data) do
    case color(data) do
      {:ok, value, <<>>} -> value
      _ -> data
    end
  end

  defp argument_value(_, data), do: data

  defp vector_options(data) do
    with {:ok, fill, rest} <- fill_options(data),
         {:ok, stroke,
          <<width::binary-size(4), cap::32, join::32, miter::binary-size(4), count::32,
            dashes::binary>>} <- fill_options(rest),
         true <- count <= 4096 and byte_size(dashes) == count * 4 do
      %{
        fill: fill,
        stroke:
          Map.merge(stroke, %{
            line_width: B.float(width),
            cap: B.enum([:butt, :round, :square], cap),
            join: B.enum([:miter, :round, :bevel], join),
            miter_limit: B.float(miter),
            dashes: for(<<n::binary-size(4) <- dashes>>, do: B.float(n))
          })
      }
    else
      _ -> data
    end
  end

  defp fill_options(<<style::32, antialias::32, rest::binary>>) do
    with {:ok, color, rest} <- color(rest),
         {:ok, name, rest} <- B.string(rest),
         {:ok, collection, <<internal::32, tail::binary>>} <- B.string(rest) do
      {:ok,
       %{
         style: B.enum([:solid, :pattern], style),
         antialias: antialias != 0,
         color: color,
         pattern: %{name: name, collection: collection, internal: internal != 0}
       }, tail}
    else
      _ -> :error
    end
  end

  defp fill_options(_), do: :error

  defp color(data) do
    with {:ok, encoding, rest} <- B.string(data),
         {:ok, samples, rest} <- B.blob(rest),
         {:ok, icc, tail} <- B.blob(rest) do
      {:ok, %{encoding: encoding, samples: samples, icc_profile: icc}, tail}
    else
      _ -> :error
    end
  end

  defp warn(state, warning), do: %{state | warnings: [warning | state.warnings]}
end
