defmodule FormatParser.Image.JPEGSegments do
  @moduledoc false

  alias FormatParser.Metadata.{Exif, ICC, IPTC}
  @sof_codes [0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF, 0xF7]
  @encodings %{
    0xC0 => :baseline_dct,
    0xC1 => :extended_sequential_dct,
    0xC2 => :progressive_dct,
    0xC3 => :lossless,
    0xC5 => :differential_sequential_dct,
    0xC6 => :differential_progressive_dct,
    0xC7 => :differential_lossless,
    0xC9 => :arithmetic_extended_sequential_dct,
    0xCA => :arithmetic_progressive_dct,
    0xCB => :arithmetic_lossless,
    0xCD => :arithmetic_differential_sequential_dct,
    0xCE => :arithmetic_differential_progressive_dct,
    0xCF => :arithmetic_differential_lossless,
    0xF7 => :jpeg_ls
  }

  @doc false
  @spec decode(integer(), binary()) :: {:ok, atom(), any()} | :invalid | :unknown
  def decode(code, <<precision, height::16, width::16, count, components::binary>>)
      when code in @sof_codes and count > 0 and byte_size(components) == count * 3 do
    {:ok, :frames,
     %{
       marker: code,
       encoding: Map.fetch!(@encodings, code),
       sample_precision: precision,
       width_px: width,
       height_px: height,
       component_count: count,
       components:
         for(<<id, h::4, v::4, table <- components>>,
           do: %{id: id, horizontal_sampling: h, vertical_sampling: v, quantization_table: table}
         )
     }}
  end

  def decode(code, _) when code in @sof_codes, do: :invalid

  def decode(0xDA, <<count, rest::binary>>) when count > 0 and byte_size(rest) == count * 2 + 3 do
    <<components::binary-size(count * 2), start, finish, ah::4, al::4>> = rest

    {:ok, :scans,
     %{
       component_count: count,
       components:
         for(<<id, dc::4, ac::4 <- components>>, do: %{id: id, dc_table: dc, ac_table: ac}),
       spectral_start: start,
       spectral_end: finish,
       successive_high: ah,
       successive_low: al
     }}
  end

  def decode(0xDB, data), do: tables(:quantization_tables, quantization(data, []))
  def decode(0xC4, data), do: tables(:huffman_tables, huffman(data, []))

  def decode(0xCC, data) when rem(byte_size(data), 2) == 0,
    do:
      {:ok, :arithmetic_tables,
       for(<<class::4, id::4, value <- data>>, do: %{class: class, id: id, conditioning: value})}

  def decode(0xDD, <<interval::16>>), do: {:ok, :restart_intervals, interval}
  def decode(0xDC, <<lines::16>>), do: {:ok, :number_of_lines, lines}

  def decode(0xDE, <<precision, height::16, width::16, count, components::binary>>)
      when byte_size(components) == count * 3,
      do:
        {:ok, :hierarchical_frames,
         %{
           sample_precision: precision,
           height_px: height,
           width_px: width,
           components:
             for(<<id, h::4, v::4, table <- components>>,
               do: %{
                 id: id,
                 horizontal_sampling: h,
                 vertical_sampling: v,
                 quantization_table: table
               }
             )
         }}

  def decode(0xDF, <<h::4, v::4>>), do: {:ok, :expansions, %{horizontal: h, vertical: v}}
  def decode(0xFE, data), do: {:ok, :comments, :binary.copy(data)}

  def decode(0xE0, <<"JFIF", 0, major, minor, unit, x::16, y::16, w, h, thumbnail::binary>>)
      when byte_size(thumbnail) == w * h * 3,
      do:
        {:ok, :jfif,
         %{
           version: {major, minor},
           density_unit: unit,
           x_density: x,
           y_density: y,
           thumbnail_width_px: w,
           thumbnail_height_px: h,
           thumbnail_rgb: :binary.copy(thumbnail)
         }}

  def decode(0xE0, <<"JFXX", 0, 0x10, data::binary>>),
    do: {:ok, :jfxx, %{encoding: :jpeg, data: :binary.copy(data)}}

  def decode(0xE0, <<"JFXX", 0, 0x11, width, height, palette::binary-size(768), data::binary>>)
      when byte_size(data) == width * height,
      do:
        {:ok, :jfxx,
         %{
           encoding: :indexed,
           width_px: width,
           height_px: height,
           palette_rgb: :binary.copy(palette),
           data: :binary.copy(data)
         }}

  def decode(0xE0, <<"JFXX", 0, 0x13, width, height, data::binary>>)
      when byte_size(data) == width * height * 3,
      do:
        {:ok, :jfxx,
         %{encoding: :rgb, width_px: width, height_px: height, data: :binary.copy(data)}}

  def decode(0xE1, <<"Exif", 0, 0, data::binary>>),
    do: {:ok, :exif, %{data: :binary.copy(data), decoded: Exif.parse(data)}}

  def decode(0xE1, <<"http://ns.adobe.com/xap/1.0/", 0, data::binary>>),
    do: {:ok, :xmp, :binary.copy(data)}

  def decode(
        0xE1,
        <<"http://ns.adobe.com/xmp/extension/", 0, guid::binary-size(32), size::32, offset::32,
          data::binary>>
      ),
      do:
        {:ok, :extended_xmp_chunks,
         %{guid: guid, total_size: size, offset: offset, data: :binary.copy(data)}}

  def decode(0xE2, <<"ICC_PROFILE", 0, index, count, data::binary>>),
    do: {:ok, :icc_chunks, %{sequence: index, count: count, data: :binary.copy(data)}}

  def decode(0xE2, <<"MPF", 0, data::binary>>),
    do: {:ok, :mpf, %{data: :binary.copy(data), decoded: Exif.parse(data)}}

  # JPEG XT/JUMBF packet envelope. Keep payload opaque rather than interpreting
  # arbitrary nested box contents or claiming C2PA authenticity.
  def decode(0xEB, <<"JP", instance::16, sequence::32, data::binary>>),
    do: {:ok, :jumbf_packets, %{instance: instance, sequence: sequence, data: :binary.copy(data)}}

  def decode(0xED, <<"Photoshop 3.0", 0, data::binary>>),
    do: {:ok, :photoshop_chunks, :binary.copy(data)}

  def decode(0xEE, <<"Adobe", version::16, flags0::16, flags1::16, transform>>),
    do:
      {:ok, :adobe,
       %{version: version, flags0: flags0, flags1: flags1, color_transform: transform}}

  def decode(
        0xE8,
        <<"SPIFF", 0, major, minor, profile, components, height::32, width::32, space, bits,
          compression, unit, v_resolution::32, h_resolution::32>>
      ),
      do:
        {:ok, :spiff,
         %{
           version: {major, minor},
           profile_id: profile,
           component_count: components,
           height_px: height,
           width_px: width,
           color_space: space,
           bits_per_sample: bits,
           compression: compression,
           resolution_unit: unit,
           vertical_resolution: v_resolution,
           horizontal_resolution: h_resolution
         }}

  def decode(code, _) when code in [0xDA, 0xDB, 0xC4, 0xCC, 0xDD, 0xDC, 0xDE, 0xDF], do: :invalid
  def decode(_, _), do: :unknown

  defp tables(_, :invalid), do: :invalid
  defp tables(key, items), do: {:ok, key, items}

  defp quantization(<<>>, acc), do: Enum.reverse(acc)

  defp quantization(<<0::4, id::4, values::binary-size(64), rest::binary>>, acc),
    do:
      quantization(rest, [%{id: id, precision_bits: 8, values: :binary.bin_to_list(values)} | acc])

  defp quantization(<<1::4, id::4, values::binary-size(128), rest::binary>>, acc),
    do:
      quantization(rest, [
        %{id: id, precision_bits: 16, values: for(<<v::16 <- values>>, do: v)} | acc
      ])

  defp quantization(_, _), do: :invalid

  defp huffman(<<>>, acc), do: Enum.reverse(acc)

  defp huffman(<<class::4, id::4, counts::binary-size(16), rest::binary>>, acc) do
    counts = :binary.bin_to_list(counts)
    size = Enum.sum(counts)

    case rest do
      <<symbols::binary-size(size), tail::binary>> ->
        huffman(tail, [
          %{
            class: class,
            id: id,
            code_length_counts: counts,
            symbols: :binary.bin_to_list(symbols)
          }
          | acc
        ])

      _ ->
        :invalid
    end
  end

  defp huffman(_, _), do: :invalid

  @doc false
  @spec assemble(map()) :: map()
  def assemble(metadata) do
    metadata |> assemble_icc() |> assemble_xmp() |> assemble_photoshop()
  end

  defp assemble_icc(%{icc_chunks: chunks} = metadata) do
    sorted = Enum.sort_by(chunks, & &1.sequence)
    count = hd(sorted).count

    if count > 0 and Enum.map(sorted, & &1.sequence) == Enum.to_list(1..count) and
         Enum.all?(sorted, &(&1.count == count)) do
      profile = IO.iodata_to_binary(Enum.map(sorted, & &1.data))
      Map.put(metadata, :icc_profile, %{data: profile, decoded: ICC.parse(profile)})
    else
      Map.put(metadata, :icc_profile, %{error: :incomplete_or_inconsistent_chunks})
    end
  end

  defp assemble_icc(metadata), do: metadata

  defp assemble_xmp(%{extended_xmp_chunks: chunks} = metadata) do
    packets =
      chunks
      |> Enum.group_by(& &1.guid)
      |> Enum.map(fn {guid, group} ->
        sorted = Enum.sort_by(group, & &1.offset)
        size = hd(sorted).total_size

        case contiguous(sorted, size, 0, []) do
          {:ok, data} -> %{guid: guid, data: data}
          :error -> %{guid: guid, error: :incomplete_or_inconsistent_chunks}
        end
      end)
      |> Enum.sort_by(& &1.guid)

    Map.put(metadata, :extended_xmp, packets)
  end

  defp assemble_xmp(metadata), do: metadata

  defp contiguous([], size, size, data), do: {:ok, IO.iodata_to_binary(Enum.reverse(data))}

  defp contiguous([%{offset: offset, total_size: size, data: bytes} | rest], size, offset, data)
       when offset + byte_size(bytes) <= size,
       do: contiguous(rest, size, offset + byte_size(bytes), [bytes | data])

  defp contiguous(_, _, _, _), do: :error

  defp assemble_photoshop(%{photoshop_chunks: chunks} = metadata),
    do: Map.put(metadata, :photoshop, chunks |> IO.iodata_to_binary() |> IPTC.resources())

  defp assemble_photoshop(metadata), do: metadata
end
