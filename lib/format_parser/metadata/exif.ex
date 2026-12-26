defmodule FormatParser.Metadata.Exif do
  @moduledoc """
  Dependency-free classic TIFF, BigTIFF and Exif directory reader.

  All supported TIFF field types are decoded irrespective of the tag number.
  Common IFD0, Exif, GPS and interoperability tags receive readable names;
  unknown tags retain their numeric IDs. Vendor MakerNotes and opaque profiles
  are not interpreted. Offsets are relative to the TIFF header.

  Directories, entries and value bytes have explicit resource limits. A
  malformed field produces a warning instead of raising.
  """
  @max_dirs 128
  @max_entries 4096
  @max_values 65_536
  @max_bytes 8 * 1024 * 1024
  @widths %{
    1 => 1,
    2 => 1,
    3 => 2,
    4 => 4,
    5 => 8,
    6 => 1,
    7 => 1,
    8 => 2,
    9 => 4,
    10 => 8,
    11 => 4,
    12 => 8,
    13 => 4,
    16 => 8,
    17 => 8,
    18 => 8
  }
  @ifd_tags %{
    0x00FE => :new_subfile_type,
    0x00FF => :subfile_type,
    0x0100 => :image_width,
    0x0101 => :image_length,
    0x0102 => :bits_per_sample,
    0x0103 => :compression,
    0x0106 => :photometric_interpretation,
    0x0107 => :thresholding,
    0x0108 => :cell_width,
    0x0109 => :cell_length,
    0x010A => :fill_order,
    0x010D => :document_name,
    0x010E => :image_description,
    0x010F => :make,
    0x0110 => :model,
    0x0111 => :strip_offsets,
    0x0112 => :orientation,
    0x0115 => :samples_per_pixel,
    0x0116 => :rows_per_strip,
    0x0117 => :strip_byte_counts,
    0x0118 => :min_sample_value,
    0x0119 => :max_sample_value,
    0x011A => :x_resolution,
    0x011B => :y_resolution,
    0x011C => :planar_configuration,
    0x011D => :page_name,
    0x011E => :x_position,
    0x011F => :y_position,
    0x0120 => :free_offsets,
    0x0121 => :free_byte_counts,
    0x0122 => :gray_response_unit,
    0x0123 => :gray_response_curve,
    0x0124 => :t4_options,
    0x0125 => :t6_options,
    0x0128 => :resolution_unit,
    0x0129 => :page_number,
    0x012D => :transfer_function,
    0x0131 => :software,
    0x0132 => :date_time,
    0x013B => :artist,
    0x013C => :host_computer,
    0x013D => :predictor,
    0x013E => :white_point,
    0x013F => :primary_chromaticities,
    0x0140 => :color_map,
    0x0141 => :halftone_hints,
    0x0142 => :tile_width,
    0x0143 => :tile_length,
    0x0144 => :tile_offsets,
    0x0145 => :tile_byte_counts,
    0x014A => :sub_ifds,
    0x014C => :ink_set,
    0x014D => :ink_names,
    0x014E => :number_of_inks,
    0x0150 => :dot_range,
    0x0151 => :target_printer,
    0x0152 => :extra_samples,
    0x0153 => :sample_format,
    0x0154 => :s_min_sample_value,
    0x0155 => :s_max_sample_value,
    0x0156 => :transfer_range,
    0x0157 => :clip_path,
    0x0158 => :x_clip_path_units,
    0x0159 => :y_clip_path_units,
    0x015A => :indexed,
    0x015B => :jpeg_tables,
    0x015F => :opi_proxy,
    0x0190 => :global_parameters_ifd,
    0x0191 => :profile_type,
    0x0192 => :fax_profile,
    0x0193 => :coding_methods,
    0x0194 => :version_year,
    0x0195 => :mode_number,
    0x01B1 => :decode,
    0x01B2 => :default_image_color,
    0x0200 => :jpeg_proc,
    0x0201 => :jpeg_interchange_format,
    0x0202 => :jpeg_interchange_format_length,
    0x0203 => :jpeg_restart_interval,
    0x0205 => :jpeg_lossless_predictors,
    0x0206 => :jpeg_point_transforms,
    0x0207 => :jpeg_q_tables,
    0x0208 => :jpeg_dc_tables,
    0x0209 => :jpeg_ac_tables,
    0x0211 => :ycbcr_coefficients,
    0x0212 => :ycbcr_subsampling,
    0x0213 => :ycbcr_positioning,
    0x0214 => :reference_black_white,
    0x022F => :strip_row_counts,
    0x02BC => :xmp,
    0x0320 => :image_id,
    0x80E3 => :matteing,
    0x80E4 => :data_type,
    0x80E5 => :image_depth,
    0x80E6 => :tile_depth,
    0x828D => :cfa_repeat_pattern_dim,
    0x828E => :cfa_pattern,
    0x8298 => :copyright,
    0x830E => :model_pixel_scale,
    0x83BB => :iptc,
    0x8482 => :model_tiepoint,
    0x85D8 => :model_transformation,
    0x8649 => :photoshop_resources,
    0x8769 => :exif_ifd,
    0x8773 => :icc_profile,
    0x87AF => :geo_key_directory,
    0x87B0 => :geo_double_params,
    0x87B1 => :geo_ascii_params,
    0x8825 => :gps_ifd,
    0xC612 => :dng_version,
    0xC613 => :dng_backward_version,
    0xC614 => :unique_camera_model,
    0xC61A => :black_level,
    0xC61D => :white_level,
    0xC68D => :active_area
  }
  @exif_tags %{
    0x829A => :exposure_time,
    0x829D => :f_number,
    0x8822 => :exposure_program,
    0x8824 => :spectral_sensitivity,
    0x8827 => :photographic_sensitivity,
    0x8828 => :oecf,
    0x8830 => :sensitivity_type,
    0x8831 => :standard_output_sensitivity,
    0x8832 => :recommended_exposure_index,
    0x8833 => :iso_speed,
    0x8834 => :iso_speed_latitude_yyy,
    0x8835 => :iso_speed_latitude_zzz,
    0x9000 => :exif_version,
    0x9003 => :date_time_original,
    0x9004 => :date_time_digitized,
    0x9010 => :offset_time,
    0x9011 => :offset_time_original,
    0x9012 => :offset_time_digitized,
    0x9101 => :components_configuration,
    0x9102 => :compressed_bits_per_pixel,
    0x9201 => :shutter_speed_value,
    0x9202 => :aperture_value,
    0x9203 => :brightness_value,
    0x9204 => :exposure_bias_value,
    0x9205 => :max_aperture_value,
    0x9206 => :subject_distance,
    0x9207 => :metering_mode,
    0x9208 => :light_source,
    0x9209 => :flash,
    0x920A => :focal_length,
    0x9214 => :subject_area,
    0x927C => :maker_note,
    0x9286 => :user_comment,
    0x9290 => :sub_sec_time,
    0x9291 => :sub_sec_time_original,
    0x9292 => :sub_sec_time_digitized,
    0x9400 => :temperature,
    0x9401 => :humidity,
    0x9402 => :pressure,
    0x9403 => :water_depth,
    0x9404 => :acceleration,
    0x9405 => :camera_elevation_angle,
    0xA000 => :flashpix_version,
    0xA001 => :color_space,
    0xA002 => :pixel_x_dimension,
    0xA003 => :pixel_y_dimension,
    0xA004 => :related_sound_file,
    0xA005 => :interoperability_ifd,
    0xA20B => :flash_energy,
    0xA20C => :spatial_frequency_response,
    0xA20E => :focal_plane_x_resolution,
    0xA20F => :focal_plane_y_resolution,
    0xA210 => :focal_plane_resolution_unit,
    0xA214 => :subject_location,
    0xA215 => :exposure_index,
    0xA217 => :sensing_method,
    0xA300 => :file_source,
    0xA301 => :scene_type,
    0xA302 => :cfa_pattern,
    0xA401 => :custom_rendered,
    0xA402 => :exposure_mode,
    0xA403 => :white_balance,
    0xA404 => :digital_zoom_ratio,
    0xA405 => :focal_length_in_35mm_film,
    0xA406 => :scene_capture_type,
    0xA407 => :gain_control,
    0xA408 => :contrast,
    0xA409 => :saturation,
    0xA40A => :sharpness,
    0xA40B => :device_setting_description,
    0xA40C => :subject_distance_range,
    0xA420 => :image_unique_id,
    0xA430 => :camera_owner_name,
    0xA431 => :body_serial_number,
    0xA432 => :lens_specification,
    0xA433 => :lens_make,
    0xA434 => :lens_model,
    0xA435 => :lens_serial_number,
    0xA460 => :composite_image,
    0xA461 => :source_image_number_of_composite_image,
    0xA462 => :source_exposure_times_of_composite_image,
    0xA500 => :gamma
  }
  @gps_tags %{
    0 => :gps_version_id,
    1 => :gps_latitude_ref,
    2 => :gps_latitude,
    3 => :gps_longitude_ref,
    4 => :gps_longitude,
    5 => :gps_altitude_ref,
    6 => :gps_altitude,
    7 => :gps_time_stamp,
    8 => :gps_satellites,
    9 => :gps_status,
    10 => :gps_measure_mode,
    11 => :gps_dop,
    12 => :gps_speed_ref,
    13 => :gps_speed,
    14 => :gps_track_ref,
    15 => :gps_track,
    16 => :gps_img_direction_ref,
    17 => :gps_img_direction,
    18 => :gps_map_datum,
    19 => :gps_dest_latitude_ref,
    20 => :gps_dest_latitude,
    21 => :gps_dest_longitude_ref,
    22 => :gps_dest_longitude,
    23 => :gps_dest_bearing_ref,
    24 => :gps_dest_bearing,
    25 => :gps_dest_distance_ref,
    26 => :gps_dest_distance,
    27 => :gps_processing_method,
    28 => :gps_area_information,
    29 => :gps_date_stamp,
    30 => :gps_differential,
    31 => :gps_h_positioning_error
  }
  @interop_tags %{
    1 => :interoperability_index,
    2 => :interoperability_version,
    0x1000 => :related_image_file_format,
    0x1001 => :related_image_width,
    0x1002 => :related_image_length
  }

  @doc "Reads a classic TIFF, BigTIFF or Exif payload (with or without the Exif identifier)."
  @spec parse(binary()) :: {:ok, map()} | {:error, atom()}
  def parse(<<"Exif", 0, 0, tiff::binary>>), do: parse(tiff)

  def parse(<<"II", 42::little-16, offset::little-32, _::binary>> = tiff),
    do: read(tiff, :little, offset, 4)

  def parse(<<"MM", 42::16, offset::32, _::binary>> = tiff), do: read(tiff, :big, offset, 4)

  def parse(<<"II", 43::little-16, 8::little-16, 0::16, offset::little-64, _::binary>> = tiff),
    do: read(tiff, :little, offset, 8)

  def parse(<<"MM", 43::16, 8::16, 0::16, offset::64, _::binary>> = tiff),
    do: read(tiff, :big, offset, 8)

  def parse(_), do: {:error, :invalid_tiff_header}

  defp read(tiff, endian, offset, offset_size) do
    state = %{
      data: tiff,
      endian: endian,
      offset_size: offset_size,
      header_size: if(offset_size == 4, do: 8, else: 16),
      directories: [],
      warnings: [],
      seen: MapSet.new(),
      entries_left: @max_entries,
      bytes_left: min(@max_bytes, byte_size(tiff) * 2)
    }

    state = if offset == 0, do: warn(state, :missing_ifd), else: walk([{offset, :ifd0}], state)
    directories = Enum.reverse(state.directories)

    {:ok,
     %{
       byte_order: endian,
       container: if(offset_size == 4, do: :classic, else: :bigtiff),
       directories: directories,
       warnings: Enum.reverse(state.warnings),
       thumbnail: thumbnail(directories, tiff)
     }}
  end

  defp walk([], state), do: state

  defp walk(_, %{entries_left: left} = state) when left <= 0,
    do: warn(state, :entry_limit_reached)

  defp walk([{0, _} | queue], state), do: walk(queue, state)

  defp walk([{offset, kind} | queue], state) do
    cond do
      MapSet.size(state.seen) >= @max_dirs ->
        warn(state, :directory_limit_reached)

      MapSet.member?(state.seen, offset) ->
        walk(queue, warn(state, {:repeated_ifd_offset, offset}))

      offset < state.header_size ->
        walk(queue, warn(state, {:invalid_ifd_offset, offset}))

      true ->
        read_directory(offset, kind, queue, %{state | seen: MapSet.put(state.seen, offset)})
    end
  end

  defp read_directory(offset, kind, queue, state) do
    count_size = if state.offset_size == 4, do: 2, else: 8
    entry_size = 4 + 2 * state.offset_size

    with {:ok, count_bytes} <- slice(state.data, offset, count_size),
         count = unsigned(count_bytes, state.endian),
         true <- count <= state.entries_left,
         {:ok, block} <-
           slice(state.data, offset + count_size, count * entry_size + state.offset_size) do
      <<entries::binary-size(count * entry_size), next::binary>> = block
      state = %{state | entries_left: state.entries_left - count}
      {fields, state} = read_entries(entries, kind, state, [])
      next_offset = unsigned(next, state.endian)
      directory = %{kind: kind, offset: offset, next_offset: next_offset, entries: fields}
      subdirs = Enum.flat_map(fields, &directory_pointers/1)
      next_kind = if kind == :ifd0, do: :ifd1, else: kind

      next = {next_offset, next_kind}

      pending =
        if kind in [:ifd0, :ifd1], do: [next | subdirs ++ queue], else: subdirs ++ [next | queue]

      walk(pending, %{
        state
        | directories: [directory | state.directories]
      })
    else
      false -> walk(queue, warn(state, {:entry_limit_reached, offset}))
      _ -> walk(queue, warn(state, {:invalid_ifd, offset}))
    end
  end

  defp read_entries(<<>>, _, state, acc), do: {Enum.reverse(acc), state}

  defp read_entries(data, kind, state, acc) do
    size = state.offset_size

    <<tag::binary-size(2), type::binary-size(2), count::binary-size(size),
      value::binary-size(size), rest::binary>> = data

    tag = unsigned(tag, state.endian)
    type = unsigned(type, state.endian)
    count = unsigned(count, state.endian)
    field = %{tag: tag, name: tag_name(kind, tag), type: type, count: count}
    {field, state} = read_value(field, value, state)
    read_entries(rest, kind, state, [field | acc])
  end

  defp read_value(%{type: type, count: count} = field, raw, state) do
    case Map.fetch(@widths, type) do
      {:ok, width} ->
        read_typed_value(field, raw, width * count, state)

      :error ->
        {Map.put(field, :raw_value_or_offset, :binary.copy(raw)),
         warn(state, {:unknown_field_type, field.tag, type})}
    end
  end

  defp read_typed_value(field, raw, size, state) when size > state.bytes_left,
    do:
      {Map.put(field, :raw_value_or_offset, :binary.copy(raw)),
       warn(state, {:value_limit_reached, field.tag})}

  defp read_typed_value(%{count: count, type: type} = field, raw, size, state)
       when count > @max_values and type not in [1, 2, 7],
       do:
         {Map.put(field, :raw_value_or_offset, :binary.copy(raw)),
          warn(state, {:value_count_limit_reached, field.tag, size})}

  defp read_typed_value(field, raw, size, state) do
    result =
      if size <= state.offset_size,
        do: slice(raw, 0, size),
        else: slice(state.data, unsigned(raw, state.endian), size)

    case result do
      {:ok, data} ->
        raw_data = :binary.copy(data)
        value = decode(field.type, raw_data, state.endian)
        field = Map.merge(field, %{value: value, raw_data: raw_data})
        {field, %{state | bytes_left: state.bytes_left - size}}

      _ ->
        {Map.put(field, :raw_value_or_offset, :binary.copy(raw)),
         warn(state, {:invalid_value_offset, field.tag})}
    end
  end

  defp decode(2, data, _), do: strip_final_nul(data)
  defp decode(7, data, _), do: data
  defp decode(1, data, _) when byte_size(data) > @max_values, do: data

  defp decode(type, data, endian) do
    width = Map.fetch!(@widths, type)
    values = for <<value::binary-size(width) <- data>>, do: decode_scalar(type, value, endian)

    case values do
      [one] -> one
      _ -> values
    end
  end

  defp decode_scalar(type, data, endian) when type in [1, 3, 4, 13, 16, 18],
    do: unsigned(data, endian)

  defp decode_scalar(type, data, endian) when type in [6, 8, 9, 17], do: signed(data, endian)

  defp decode_scalar(5, <<a::binary-size(4), b::binary-size(4)>>, endian),
    do: {unsigned(a, endian), unsigned(b, endian)}

  defp decode_scalar(10, <<a::binary-size(4), b::binary-size(4)>>, endian),
    do: {signed(a, endian), signed(b, endian)}

  defp decode_scalar(type, data, endian) when type in [11, 12], do: float(data, endian)

  defp float(data, endian) do
    bits = bit_size(data)

    case {endian, data} do
      {:big, <<value::float-size(bits)>>} -> value
      {:little, <<value::little-float-size(bits)>>} -> value
      _ -> %{ieee754_bits: unsigned(data, endian)}
    end
  end

  defp unsigned(data, :little), do: :binary.decode_unsigned(data, :little)
  defp unsigned(data, :big), do: :binary.decode_unsigned(data, :big)

  defp signed(data, endian) do
    size = bit_size(data)

    case {endian, data} do
      {:little, <<value::little-signed-size(size)>>} -> value
      {:big, <<value::signed-size(size)>>} -> value
    end
  end

  defp strip_final_nul(<<>>), do: <<>>

  defp strip_final_nul(data) do
    len = byte_size(data) - 1

    case data do
      <<text::binary-size(len), 0>> -> :binary.copy(text)
      _ -> :binary.copy(data)
    end
  end

  defp tag_name(:exif, tag), do: Map.get(@exif_tags, tag)
  defp tag_name(:gps, tag), do: Map.get(@gps_tags, tag)
  defp tag_name(:interoperability, tag), do: Map.get(@interop_tags, tag)
  defp tag_name(_, tag), do: Map.get(@ifd_tags, tag)

  defp directory_pointers(%{name: name, value: value})
       when name in [
              :exif_ifd,
              :gps_ifd,
              :interoperability_ifd,
              :sub_ifds,
              :global_parameters_ifd
            ] do
    kind =
      %{
        exif_ifd: :exif,
        gps_ifd: :gps,
        interoperability_ifd: :interoperability,
        sub_ifds: :sub_ifd,
        global_parameters_ifd: :global_parameters
      }[name]

    value
    |> List.wrap()
    |> Enum.filter(&is_integer/1)
    |> Enum.take(@max_dirs)
    |> Enum.map(&{&1, kind})
  end

  defp directory_pointers(%{type: type, value: value}) when type in [13, 18] do
    value
    |> List.wrap()
    |> Enum.filter(&is_integer/1)
    |> Enum.take(@max_dirs)
    |> Enum.map(&{&1, :sub_ifd})
  end

  defp directory_pointers(_), do: []

  defp thumbnail(directories, data) do
    with %{entries: entries} <- Enum.find(directories, &(&1.kind == :ifd1)),
         %{value: offset} when is_integer(offset) <- Enum.find(entries, &(&1.tag == 0x0201)),
         %{value: length} when is_integer(length) and length <= @max_bytes <-
           Enum.find(entries, &(&1.tag == 0x0202)),
         {:ok, contents} <- slice(data, offset, length) do
      %{offset: offset, length: length, data: :binary.copy(contents)}
    else
      _ -> nil
    end
  end

  defp slice(data, offset, length)
       when offset >= 0 and length >= 0 and offset + length <= byte_size(data),
       do: {:ok, binary_part(data, offset, length)}

  defp slice(_, _, _), do: :error
  defp warn(state, reason), do: %{state | warnings: [reason | state.warnings]}
end
