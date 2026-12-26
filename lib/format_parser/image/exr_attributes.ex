defmodule FormatParser.Image.EXRAttributes do
  @moduledoc false
  import Bitwise

  @compression [
    :none,
    :rle,
    :zips,
    :zip,
    :piz,
    :pxr24,
    :b44,
    :b44a,
    :dwaa,
    :dwab,
    :htj2k256,
    :htj2k32,
    :lj2k,
    :zstd
  ]
  @vectors %{
    "v2f" => {2, 32},
    "v3f" => {3, 32},
    "v2d" => {2, 64},
    "v3d" => {3, 64},
    "m33f" => {9, 32},
    "m44f" => {16, 32},
    "m33d" => {9, 64},
    "m44d" => {16, 64}
  }
  @enums %{
    "compression" => @compression,
    "lineOrder" => [:increasing_y, :decreasing_y, :random_y],
    "envmap" => [:latlong, :cube],
    "deepImageState" => [:messy, :sorted, :non_overlapping, :tidy]
  }
  @known ~w(box2i box2f bytes chlist chromaticities double float floatvector int keycode
            preview rational string stringvector tiledesc timecode v2i v3i idmanifest) ++
           Map.keys(@vectors) ++ Map.keys(@enums)
  @max_vector 16_384

  @doc "Decodes a bounded, typed header attribute; unknown values remain opaque."
  @spec decode(binary(), binary(), pos_integer()) :: {:ok, term()} | :invalid | :unknown
  def decode(type, data, name_limit) do
    case value(type, data, name_limit) do
      nil -> if type in @known, do: :invalid, else: :unknown
      decoded -> {:ok, decoded}
    end
  end

  @doc "Reads a bounded zero-terminated name without scanning the remaining image."
  @spec name(binary(), pos_integer()) :: {:ok, binary(), binary()} | :error
  def name(data, limit) do
    scope = min(byte_size(data), limit + 1)

    case :binary.match(data, <<0>>, scope: {0, scope}) do
      {size, 1} when size > 0 ->
        <<name::binary-size(size), 0, rest::binary>> = data
        {:ok, name, rest}

      _ ->
        :error
    end
  end

  defp value("int", <<n::little-signed-32>>, _), do: n
  defp value("float", <<n::binary-size(4)>>, _), do: float(n, 32)
  defp value("double", <<n::binary-size(8)>>, _), do: float(n, 64)
  defp value("string", data, _), do: data

  defp value(
         "box2i",
         <<x::little-signed-32, y::little-signed-32, r::little-signed-32, b::little-signed-32>>,
         _
       ) do
    %{min: [x, y], max: [r, b], width: r - x + 1, height: b - y + 1}
  end

  defp value("box2f", <<data::binary-size(16)>>, _) do
    [x, y, r, b] = floats(data, 32)
    %{min: [x, y], max: [r, b]}
  end

  defp value("chromaticities", <<data::binary-size(32)>>, _) do
    [red, green, blue, white] = Enum.chunk_every(floats(data, 32), 2)
    %{red: red, green: green, blue: blue, white: white}
  end

  defp value("v2i", <<x::little-signed-32, y::little-signed-32>>, _), do: [x, y]

  defp value("v3i", <<x::little-signed-32, y::little-signed-32, z::little-signed-32>>, _),
    do: [x, y, z]

  defp value(type, data, _) when is_map_key(@vectors, type) do
    {count, bits} = Map.fetch!(@vectors, type)
    if bit_size(data) == count * bits, do: floats(data, bits)
  end

  defp value("floatvector", data, _)
       when rem(byte_size(data), 4) == 0 and byte_size(data) <= @max_vector * 4,
       do: floats(data, 32)

  defp value(type, <<code>>, _) when is_map_key(@enums, type),
    do: enum(Map.fetch!(@enums, type), code)

  defp value("rational", <<numerator::little-signed-32, denominator::little-32>>, _) do
    %{
      numerator: numerator,
      denominator: denominator,
      value: if(denominator != 0, do: numerator / denominator)
    }
  end

  defp value("keycode", <<data::binary-size(28)>>, _) do
    keys = [
      :film_mfc_code,
      :film_type,
      :prefix,
      :count,
      :perf_offset,
      :perfs_per_frame,
      :perfs_per_count
    ]

    Map.new(Enum.zip(keys, for(<<n::little-signed-32 <- data>>, do: n)))
  end

  defp value("timecode", <<time::little-32, user::little-32>>, _), do: timecode(time, user)

  defp value("tiledesc", <<width::little-32, height::little-32, mode>>, _) do
    %{
      width: width,
      height: height,
      mode_code: mode,
      level_mode: enum([:one_level, :mipmap, :ripmap], mode &&& 15),
      rounding_mode: enum([:down, :up], mode >>> 4)
    }
  end

  defp value("preview", <<w::little-32, h::little-32, pixels::binary>>, _)
       when byte_size(pixels) == w * h * 4,
       do: %{width: w, height: h, byte_count: byte_size(pixels)}

  defp value("bytes", <<n::little-32, hint::binary-size(n), data::binary>>, _),
    do: %{type_hint: hint, data: data}

  defp value("idmanifest", <<n::little-64, compressed::binary>>, _),
    do: %{
      uncompressed_size: n,
      compressed_size: byte_size(compressed),
      compressed_data: compressed
    }

  defp value("stringvector", data, _), do: strings(data, [], @max_vector)
  defp value("chlist", data, limit), do: channels(data, limit, [], 4096)
  defp value(_, _, _), do: nil

  defp floats(data, bits) do
    for <<n::bitstring-size(bits) <- data>>, do: float(n, bits)
  end

  defp float(data, bits) do
    case data do
      <<n::little-float-size(bits)>> -> n
      <<n::little-integer-size(bits)>> -> {:non_finite, n}
    end
  end

  defp enum(values, code) when code >= 0, do: Enum.at(values, code, {:unknown, code})
  defp enum(_, code), do: {:unknown, code}

  defp strings(<<>>, acc, _), do: Enum.reverse(acc)

  defp strings(<<n::little-signed-32, s::binary-size(n), rest::binary>>, acc, left)
       when n >= 0 and left > 0,
       do: strings(rest, [s | acc], left - 1)

  defp strings(_, _, _), do: nil

  defp channels(<<0>>, _, acc, _), do: Enum.reverse(acc)

  defp channels(data, limit, acc, left) when left > 0 do
    case name(data, limit) do
      {:ok, name,
       <<type::little-signed-32, linear, reserved::binary-size(3), x::little-signed-32,
         y::little-signed-32, rest::binary>>} ->
        channel = %{
          name: name,
          pixel_type: enum([:uint, :half, :float], type),
          pixel_type_code: type,
          p_linear: linear == 1,
          p_linear_code: linear,
          reserved: reserved,
          x_sampling: x,
          y_sampling: y
        }

        channels(rest, limit, [channel | acc], left - 1)

      _ ->
        nil
    end
  end

  defp channels(_, _, _, _), do: nil

  defp timecode(time, user) do
    %{
      time_and_flags: time,
      user_data: user,
      hours: bcd(time >>> 24, 3),
      minutes: bcd(time >>> 16, 7),
      seconds: bcd(time >>> 8, 7),
      frames: bcd(time, 3),
      drop_frame: bit?(time, 6),
      color_frame: bit?(time, 7),
      field_phase: bit?(time, 15),
      binary_group_flags: [bit?(time, 23), bit?(time, 30), bit?(time, 31)],
      binary_groups: for(i <- 0..7, do: user >>> (i * 4) &&& 15)
    }
  end

  defp bcd(value, tens_mask), do: (value &&& 15) + 10 * (value >>> 4 &&& tens_mask)
  defp bit?(value, bit), do: (value &&& 1 <<< bit) != 0
end
