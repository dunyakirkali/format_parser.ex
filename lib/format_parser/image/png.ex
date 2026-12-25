defmodule FormatParser.Image.PNG do
  @moduledoc """
  PNG metadata extraction based on W3C PNG Third Edition.

  Parses the chunk envelope, standard chunks and specified public extensions without decoding pixels.
  Embedded Exif and decompressed ICC profiles are returned as binaries with decoded directory metadata when available. Private
  and unrecognized chunks are inventoried and retained as bounded opaque binaries. CRC and structural
  warnings are diagnostic, not a certificate of full PNG validity.

  Metadata processing is bounded to 16 MiB and 10,000 chunks per image.
  """
  alias FormatParser.Image
  alias FormatParser.Metadata.{Exif, ICC}

  @signature <<137, 80, 78, 71, 13, 10, 26, 10>>
  @budget 16 * 1024 * 1024
  @max_chunks 10_000
  @multi_keys [
    :text,
    :suggested_palettes,
    :frames,
    :frame_data,
    :gif_control,
    :gif_application,
    :gif_text,
    :digital_signatures,
    :fractal_parameters
  ]
  @doc "Extracts PNG metadata from a complete binary without decoding image pixels."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(<<@signature, 13::32, "IHDR", header::binary-size(13), crc::32, rest::binary>> = file) do
    case header do
      <<width::32, height::32, depth, color, 0, 0, interlace>>
      when width in 1..2_147_483_647 and height in 1..2_147_483_647 and interlace in 0..1 ->
        if valid_depth?(color, depth) and crc_valid?("IHDR", header, crc) do
          intrinsics = %{
            bit_depth: depth,
            color_type: color,
            compression_method: 0,
            filter_method: 0,
            interlace_method: interlace,
            crc: crc
          }

          state = %{
            metadata: intrinsics,
            chunks: [record("IHDR", 13, crc, true, 8)],
            warnings: [],
            budget: @budget,
            offset: 33,
            count: 1,
            ended: false
          }

          state = scan(rest, state)
          metadata = finalize(state)
          %Image{format: :png, width_px: width, height_px: height, intrinsics: metadata}
        else
          {:error, file}
        end

      _ ->
        {:error, file}
    end
  end

  def parse(file), do: {:error, file}

  defp valid_depth?(0, depth), do: depth in [1, 2, 4, 8, 16]
  defp valid_depth?(3, depth), do: depth in [1, 2, 4, 8]
  defp valid_depth?(color, depth) when color in [2, 4, 6], do: depth in [8, 16]
  defp valid_depth?(_, _), do: false

  defp scan(_, %{count: count} = state) when count >= @max_chunks,
    do: warn(state, :chunk_limit_reached)

  defp scan(<<length::32, type::binary-size(4), tail::binary>>, state)
       when length <= 2_147_483_647 do
    case tail do
      <<data::binary-size(length), crc::32, rest::binary>> ->
        valid = crc_valid?(type, data, crc)

        state = %{
          state
          | chunks: [record(type, length, crc, valid, state.offset) | state.chunks],
            offset: state.offset + length + 12,
            count: state.count + 1
        }

        state =
          if valid do
            process(type, data, state)
          else
            warn(state, {:crc_mismatch, type})
          end

        continue_scan(type, rest, valid and length == 0, state)

      _ ->
        warn(state, {:truncated_chunk, type})
    end
  end

  defp scan(<<>>, state), do: state
  defp scan(_, state), do: warn(state, :truncated_or_invalid_chunk_header)

  defp continue_scan("IEND", rest, valid, state) do
    state = %{state | ended: valid}
    if rest == <<>>, do: state, else: warn(state, :trailing_bytes)
  end

  defp continue_scan(_, rest, _, state), do: scan(rest, state)

  defp crc_valid?(type, data, crc), do: :erlang.crc32(:erlang.crc32(type), data) == crc

  defp record(type, length, crc, valid, offset),
    do: %{type: type, length: length, crc: crc, crc_valid: valid, offset: offset}

  defp warn(state, reason), do: %{state | warnings: [reason | state.warnings]}

  defp process("IDAT", _, state), do: state
  defp process("IEND", <<>>, state), do: state
  defp process("IEND", _, state), do: warn(state, {:invalid_chunk, "IEND"})
  defp process("IHDR", _, state), do: warn(state, {:duplicate_chunk, "IHDR"})

  # Pixel data is never decompressed. Preserve frame sequence and compressed length.
  defp process("fdAT", <<seq::32, data::binary>>, state),
    do: put(state, :frame_data, %{sequence_number: seq, compressed_bytes: byte_size(data)})

  defp process("fdAT", _, state), do: warn(state, {:invalid_chunk, "fdAT"})

  defp process(type, data, %{budget: budget} = state) when byte_size(data) > budget,
    do: warn(state, {:metadata_limit_reached, type})

  defp process(type, data, state) do
    remaining = state.budget - byte_size(data)
    state = %{state | budget: remaining}

    case decode(type, data, state.metadata.color_type, remaining) do
      {:ok, key, value} ->
        put(state, key, value)

      {:ok, key, value, inflated_bytes} ->
        put(%{state | budget: remaining - inflated_bytes}, key, value)

      :unknown ->
        # Unknown payloads are preserved within the same metadata budget.
        # Copy to avoid retaining the original image as a sub-binary.
        put(state, :unknown_chunks, %{type: type, data: :binary.copy(data)})

      :invalid ->
        warn(state, {:invalid_chunk, type})

      {:error, :metadata_limit_reached} ->
        warn(%{state | budget: 0}, {:metadata_limit_reached, type})

      {:error, reason} ->
        warn(state, {reason, type})
    end
  end

  defp put(state, key, value) when key in [:unknown_chunks | @multi_keys] do
    %{state | metadata: Map.update(state.metadata, key, [value], &[value | &1])}
  end

  defp put(state, key, value) do
    if Map.has_key?(state.metadata, key) do
      warn(state, {:duplicate_metadata, key})
    else
      %{state | metadata: Map.put(state.metadata, key, value)}
    end
  end

  defp finalize(state) do
    chunks = Enum.reverse(state.chunks)
    state = chunk_diagnostics(state, chunks)

    metadata =
      Enum.reduce([:unknown_chunks | @multi_keys], state.metadata, fn key, acc ->
        if Map.has_key?(acc, key), do: Map.update!(acc, key, &Enum.reverse/1), else: acc
      end)

    metadata = metadata |> animation_metadata(chunks) |> embedded_metadata()

    state =
      case metadata do
        %{animation: %{num_frames: expected, actual_frames: actual}} when expected != actual ->
          warn(state, :animation_frame_count_mismatch)

        _ ->
          state
      end

    Map.merge(metadata, %{
      chunks: chunks,
      warnings: Enum.reverse(state.warnings),
      image_data_bytes:
        Enum.reduce(chunks, 0, fn c, acc -> if c.type == "IDAT", do: acc + c.length, else: acc end)
    })
  end

  defp chunk_diagnostics(state, chunks) do
    state = if state.ended, do: state, else: warn(state, :missing_or_invalid_iend)

    state =
      if Enum.any?(chunks, &(&1.type == "IDAT" and &1.crc_valid)),
        do: state,
        else: warn(state, :missing_idat)

    state =
      if state.metadata.color_type == 3 and not Map.has_key?(state.metadata, :palette),
        do: warn(state, :missing_palette),
        else: state

    state
  end

  defp embedded_metadata(metadata) do
    metadata =
      case Map.fetch(metadata, :exif) do
        {:ok, data} -> Map.put(metadata, :exif_metadata, Exif.parse(data))
        :error -> metadata
      end

    case Map.fetch(metadata, :icc_profile) do
      {:ok, %{data: profile}} -> Map.put(metadata, :icc_metadata, ICC.parse(profile))
      :error -> metadata
    end
  end

  defp animation_metadata(%{animation: animation} = metadata, chunks) do
    frames = Map.get(metadata, :frames, [])
    duration = Enum.reduce(frames, 0.0, &(&1.delay_seconds + &2))
    first_frame = Enum.find(chunks, &(&1.type in ["fcTL", "IDAT"] and &1.crc_valid))
    default_is_frame = match?(%{type: "fcTL"}, first_frame)

    Map.put(
      metadata,
      :animation,
      Map.merge(animation, %{
        duration_seconds: duration,
        actual_frames: length(frames),
        default_image_is_first_frame: default_is_frame
      })
    )
  end

  defp animation_metadata(metadata, _), do: metadata

  defp decode("PLTE", data, _, _) when byte_size(data) in 3..768 and rem(byte_size(data), 3) == 0,
    do: {:ok, :palette, for(<<r, g, b <- data>>, do: {r, g, b})}

  defp decode("tRNS", <<gray::16>>, 0, _), do: {:ok, :transparency, %{gray: gray}}

  defp decode("tRNS", <<r::16, g::16, b::16>>, 2, _),
    do: {:ok, :transparency, %{red: r, green: g, blue: b}}

  defp decode("tRNS", data, 3, _) when byte_size(data) in 1..256,
    do: {:ok, :transparency, %{alpha: :binary.bin_to_list(data)}}

  defp decode("bKGD", <<gray::16>>, color, _) when color in [0, 4],
    do: {:ok, :background, %{gray: gray}}

  defp decode("bKGD", <<r::16, g::16, b::16>>, color, _) when color in [2, 6],
    do: {:ok, :background, %{red: r, green: g, blue: b}}

  defp decode("bKGD", <<index>>, 3, _), do: {:ok, :background, %{palette_index: index}}

  defp decode("hIST", data, _, _) when byte_size(data) in 2..512 and rem(byte_size(data), 2) == 0,
    do: {:ok, :histogram, for(<<frequency::16 <- data>>, do: frequency)}

  defp decode("gAMA", <<gamma::32>>, _, _) when gamma > 0, do: {:ok, :gamma, gamma / 100_000}

  defp decode("cHRM", <<wx::32, wy::32, rx::32, ry::32, gx::32, gy::32, bx::32, by::32>>, _, _),
    do:
      {:ok, :chromaticity,
       %{
         white: point(wx, wy, 100_000),
         red: point(rx, ry, 100_000),
         green: point(gx, gy, 100_000),
         blue: point(bx, by, 100_000)
       }}

  defp decode("sRGB", <<intent>>, _, _) when intent in 0..3,
    do: {:ok, :srgb_rendering_intent, intent}

  defp decode("sBIT", <<gray>>, 0, _), do: {:ok, :significant_bits, %{gray: gray}}

  defp decode("sBIT", <<r, g, b>>, color, _) when color in [2, 3],
    do: {:ok, :significant_bits, %{red: r, green: g, blue: b}}

  defp decode("sBIT", <<gray, a>>, 4, _), do: {:ok, :significant_bits, %{gray: gray, alpha: a}}

  defp decode("sBIT", <<r, g, b, a>>, 6, _),
    do: {:ok, :significant_bits, %{red: r, green: g, blue: b, alpha: a}}

  defp decode("cICP", <<primaries, transfer, matrix, range>>, _, _),
    do:
      {:ok, :cicp,
       %{
         color_primaries: primaries,
         transfer_function: transfer,
         matrix_coefficients: matrix,
         full_range_flag: range
       }}

  defp decode(
         "mDCV",
         <<rx::16, ry::16, gx::16, gy::16, bx::16, by::16, wx::16, wy::16, max::32, min::32>>,
         _,
         _
       ),
       do:
         {:ok, :mastering_display,
          %{
            red: point(rx, ry, 50_000),
            green: point(gx, gy, 50_000),
            blue: point(bx, by, 50_000),
            white: point(wx, wy, 50_000),
            max_luminance_cd_m2: max / 10_000,
            min_luminance_cd_m2: min / 10_000
          }}

  defp decode("cLLI", <<max::32, average::32>>, _, _),
    do:
      {:ok, :content_light_level,
       %{
         max_content_light_level_cd_m2: max / 10_000,
         max_frame_average_light_level_cd_m2: average / 10_000
       }}

  defp decode("pHYs", <<x::32, y::32, unit>>, _, _) when unit in 0..1 do
    value = %{
      pixels_per_unit_x: x,
      pixels_per_unit_y: y,
      unit: if(unit == 1, do: :meter, else: :unknown)
    }

    value =
      if unit == 1, do: Map.merge(value, %{dpi_x: x * 0.0254, dpi_y: y * 0.0254}), else: value

    {:ok, :physical_dimensions, value}
  end

  defp decode("tIME", <<year::16, month, day, hour, minute, second>>, _, _)
       when month in 1..12 and day in 1..31 and hour in 0..23 and minute in 0..59 and
              second in 0..60,
       do:
         {:ok, :modified_at,
          %{
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second,
            timezone: :utc
          }}

  defp decode("eXIf", data, _, _), do: {:ok, :exif, :binary.copy(data)}

  defp decode("iCCP", data, _, budget) do
    with {:ok, name, <<0, compressed::binary>>} <- keyword(data),
         {:ok, profile} <- inflate(compressed, budget) do
      {:ok, :icc_profile, %{name: latin1(name), data: profile}, byte_size(profile)}
    else
      {:error, reason} -> {:error, reason}
      _ -> :invalid
    end
  end

  defp decode("tEXt", data, _, _) do
    case keyword(data) do
      {:ok, name, value} ->
        {:ok, :text, %{keyword: latin1(name), value: latin1(value), chunk: "tEXt"}}

      _ ->
        :invalid
    end
  end

  defp decode("zTXt", data, _, budget) do
    with {:ok, name, <<0, compressed::binary>>} <- keyword(data),
         {:ok, value} <- inflate(compressed, budget) do
      {:ok, :text, %{keyword: latin1(name), value: latin1(value), chunk: "zTXt"},
       byte_size(value)}
    else
      {:error, reason} -> {:error, reason}
      _ -> :invalid
    end
  end

  defp decode("iTXt", data, _, budget) do
    with {:ok, name, <<flag, 0, rest::binary>>} when flag in 0..1 <- keyword(data),
         {:ok, language, rest} <- split_null(rest),
         {:ok, translated, contents} <- split_null(rest),
         {:ok, value} <- if(flag == 1, do: inflate(contents, budget), else: {:ok, contents}),
         true <- String.valid?(value) and String.valid?(translated) and String.valid?(language) do
      {:ok, :text,
       %{
         keyword: latin1(name),
         language: :binary.copy(language),
         translated_keyword: :binary.copy(translated),
         value: :binary.copy(value),
         chunk: "iTXt",
         compressed: flag == 1
       }, if(flag == 1, do: byte_size(value), else: 0)}
    else
      {:error, reason} -> {:error, reason}
      _ -> :invalid
    end
  end

  defp decode("sPLT", data, _, _) do
    with {:ok, name, <<depth, entries::binary>>} <- keyword(data),
         {:ok, parsed} <- palette_entries(depth, entries) do
      {:ok, :suggested_palettes, %{name: latin1(name), sample_depth: depth, entries: parsed}}
    else
      _ -> :invalid
    end
  end

  defp decode("acTL", <<frames::32, plays::32>>, _, _) when frames > 0,
    do: {:ok, :animation, %{num_frames: frames, num_plays: plays, loops_forever: plays == 0}}

  defp decode(
         "fcTL",
         <<seq::32, width::32, height::32, x::32, y::32, num::16, den::16, dispose, blend>>,
         _,
         _
       )
       when width > 0 and height > 0 and dispose in 0..2 and blend in 0..1,
       do:
         {:ok, :frames,
          %{
            sequence_number: seq,
            width_px: width,
            height_px: height,
            x_offset: x,
            y_offset: y,
            delay_num: num,
            delay_den: den,
            delay_seconds: num / if(den == 0, do: 100, else: den),
            dispose_op: dispose,
            blend_op: blend
          }}

  # W3C special-purpose and legacy chunks. Decimal values are kept as strings
  # because the extension specification allows arbitrary range and precision.
  defp decode("oFFs", <<x::signed-32, y::signed-32, unit>>, _, _) when unit in 0..1,
    do: {:ok, :offset, %{x: x, y: y, unit: if(unit == 0, do: :pixel, else: :micrometer)}}

  defp decode("pCAL", data, _, _) do
    with {:ok, name, <<x0::signed-32, x1::signed-32, equation, count, rest::binary>>} <-
           keyword(data),
         true <- x0 != x1 and {equation, count} in [{0, 2}, {1, 3}, {2, 3}, {3, 4}],
         {:ok, unit, params} <- split_null(rest),
         {:ok, values} <- decimal_parameters(params, count, []) do
      {:ok, :calibration,
       %{
         name: latin1(name),
         original_zero: x0,
         original_max: x1,
         equation_type: equation,
         unit: latin1(unit),
         parameters: values
       }}
    else
      _ -> :invalid
    end
  end

  defp decode("sCAL", <<unit, data::binary>>, _, _) when unit in 1..2 do
    with {:ok, width, height} <- split_null(data),
         true <- positive_decimal?(width) and positive_decimal?(height) do
      {:ok, :subject_scale,
       %{
         unit: if(unit == 1, do: :meter, else: :radian),
         pixel_width: :binary.copy(width),
         pixel_height: :binary.copy(height)
       }}
    else
      _ -> :invalid
    end
  end

  defp decode("sTER", <<mode>>, _, _) when mode in 0..1,
    do: {:ok, :stereo_mode, if(mode == 0, do: :cross_fuse, else: :diverging_fuse)}

  defp decode("gIFg", <<disposal, user_input, delay::16>>, _, _),
    do:
      {:ok, :gif_control,
       %{disposal_method: disposal, user_input_flag: user_input, delay_centiseconds: delay}}

  defp decode("gIFx", <<identifier::binary-size(8), auth::binary-size(3), data::binary>>, _, _),
    do:
      {:ok, :gif_application,
       %{
         identifier: :binary.copy(identifier),
         authentication_code: :binary.copy(auth),
         data: :binary.copy(data)
       }}

  defp decode(
         "gIFt",
         <<left::signed-32, top::signed-32, width::32, height::32, cell_w, cell_h, r, g, b, br,
           bg, bb, data::binary>>,
         _,
         _
       ),
       do:
         {:ok, :gif_text,
          %{
            left: left,
            top: top,
            width: width,
            height: height,
            cell_width: cell_w,
            cell_height: cell_h,
            foreground: {r, g, b},
            background: {br, bg, bb},
            data: :binary.copy(data)
          }}

  # Extract opaque payloads without claiming signature verification or decoding
  # an unspecified fractal format.
  defp decode("dSIG", data, _, _), do: {:ok, :digital_signatures, :binary.copy(data)}
  defp decode("fRAc", data, _, _), do: {:ok, :fractal_parameters, :binary.copy(data)}

  defp decode(type, _, _, _)
       when type in ~w(PLTE tRNS bKGD hIST gAMA cHRM sRGB sBIT cICP mDCV cLLI pHYs tIME eXIf iCCP tEXt zTXt iTXt sPLT acTL fcTL oFFs pCAL sCAL sTER gIFg gIFx gIFt),
       do: :invalid

  defp decode(_, _, _, _), do: :unknown

  defp point(x, y, divisor), do: %{x: x / divisor, y: y / divisor}
  defp latin1(value), do: :unicode.characters_to_binary(value, :latin1, :utf8)

  defp split_null(value) do
    case :binary.split(value, <<0>>) do
      [first, rest] -> {:ok, first, rest}
      _ -> :invalid
    end
  end

  defp keyword(data) do
    with {:ok, name, rest} when byte_size(name) in 1..79 <- split_null(data),
         do: {:ok, name, rest}
  end

  defp decimal?(value),
    do: Regex.match?(~r/\A[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z/, value)

  defp positive_decimal?(value) do
    decimal?(value) and Regex.match?(~r/\A\+?[0-9.]*[1-9][0-9.]*(?:[eE][+-]?[0-9]+)?\z/, value)
  end

  defp decimal_parameters(data, 1, acc) do
    if decimal?(data), do: {:ok, Enum.reverse([:binary.copy(data) | acc])}, else: :invalid
  end

  defp decimal_parameters(data, count, acc) when count > 1 do
    with {:ok, value, rest} <- split_null(data),
         true <- decimal?(value) do
      decimal_parameters(rest, count - 1, [:binary.copy(value) | acc])
    else
      _ -> :invalid
    end
  end

  defp palette_entries(8, data)
       when byte_size(data) > 0 and rem(byte_size(data), 6) == 0 and byte_size(data) <= 393_216,
       do:
         {:ok,
          for(<<r, g, b, a, freq::16 <- data>>,
            do: %{red: r, green: g, blue: b, alpha: a, frequency: freq}
          )}

  defp palette_entries(16, data)
       when byte_size(data) > 0 and rem(byte_size(data), 10) == 0 and byte_size(data) <= 655_360,
       do:
         {:ok,
          for(<<r::16, g::16, b::16, a::16, freq::16 <- data>>,
            do: %{red: r, green: g, blue: b, alpha: a, frequency: freq}
          )}

  defp palette_entries(_, _), do: :invalid

  # safeInflate gives bounded output batches instead of inflating an entire
  # potentially malicious metadata stream in one allocation.
  defp inflate(compressed, budget) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z)
      result = inflate_parts(z, compressed, budget, [])
      if match?({:ok, _}, result), do: :zlib.inflateEnd(z)
      result
    catch
      :error, _ -> {:error, :invalid_compression}
    after
      :zlib.close(z)
    end
  end

  defp inflate_parts(z, input, budget, parts) do
    case :zlib.safeInflate(z, input) do
      {status, output} when status in [:continue, :finished] ->
        size = IO.iodata_length(output)

        cond do
          size > budget -> {:error, :metadata_limit_reached}
          status == :finished -> {:ok, IO.iodata_to_binary(Enum.reverse([output | parts]))}
          true -> inflate_parts(z, <<>>, budget - size, [output | parts])
        end

      _ ->
        {:error, :invalid_compression}
    end
  end
end
