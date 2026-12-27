defmodule FormatParser.Image.JXLBoxes do
  @moduledoc false
  alias FormatParser.Image.JXLFrameIndex
  alias FormatParser.Metadata.Exif

  @max_boxes 10_000
  @max_payload 1_048_576
  @max_metadata 8_388_608
  @header_budget 524_288

  @doc "Reads top-level JPEG XL boxes and a bounded prefix of the codestream."
  @spec parse(binary()) :: {binary(), map(), [term()]}
  def parse(file) do
    {boxes, warnings} = scan(file, 0, @max_boxes, [])
    brands = file_type(Enum.find(boxes, &(&1.type == "ftyp")))
    {prefix, stream, stream_warnings} = codestream(boxes, brands)
    {metadata, metadata_warnings} = metadata(boxes)

    {prefix,
     Map.merge(stream, %{
       file_type: brands,
       boxes: Enum.map(boxes, &Map.delete(&1, :payload)),
       metadata_boxes: metadata
     }), warnings ++ stream_warnings ++ metadata_warnings}
  end

  defp scan(<<>>, _, _, boxes), do: {Enum.reverse(boxes), []}
  defp scan(_, offset, 0, boxes), do: {Enum.reverse(boxes), [{:box_count_limit, offset}]}

  defp scan(data, offset, left, boxes) do
    case box(data, offset) do
      {:ok, entry, rest} -> scan(rest, offset + entry.size, left - 1, [entry | boxes])
      {:error, reason} -> {Enum.reverse(boxes), [{reason, offset}]}
    end
  end

  defp box(<<size::32, type::binary-size(4), tail::binary>> = data, offset) do
    with {:ok, size, header, tail} <- length_field(size, tail, byte_size(data)),
         true <- size >= header and size <= byte_size(data) do
      bytes = size - header
      <<payload::binary-size(bytes), rest::binary>> = tail

      {:ok,
       %{
         type: :binary.copy(type),
         size: size,
         offset: offset,
         header_size: header,
         data_offset: offset + header,
         data_length: bytes,
         payload: payload
       }, rest}
    else
      _ -> {:error, :invalid_box_size}
    end
  end

  defp box(_, _), do: {:error, :truncated_box_header}
  defp length_field(0, tail, total), do: {:ok, total, 8, tail}
  defp length_field(1, <<size::64, tail::binary>>, _), do: {:ok, size, 16, tail}
  defp length_field(1, _, _), do: :error
  defp length_field(size, tail, _), do: {:ok, size, 8, tail}

  defp file_type(%{payload: <<brand::binary-size(4), version::32, compatible::binary>>})
       when rem(byte_size(compatible), 4) == 0 and byte_size(compatible) <= 65_536 do
    %{
      major_brand: :binary.copy(brand),
      minor_version: version,
      compatible_brands: for(<<name::binary-size(4) <- compatible>>, do: :binary.copy(name))
    }
  end

  defp file_type(_), do: nil

  defp codestream(boxes, brands) do
    whole = Enum.filter(boxes, &(&1.type == "jxlc"))
    partial = Enum.filter(boxes, &(&1.type == "jxlp"))

    case {whole, partial} do
      {[%{payload: data}], []} ->
        {prefix(data),
         %{
           codestream_type: :whole,
           codestream_bytes: byte_size(data),
           codestream_complete: true,
           fragments: []
         }, []}

      {[], [_ | _]} ->
        fragments(partial, brands)

      {[], []} ->
        {<<>>, %{codestream_complete: false}, [:missing_codestream]}

      _ ->
        {<<>>, %{codestream_complete: false}, [:ambiguous_codestream]}
    end
  end

  defp prefix(data), do: :binary.copy(binary_part(data, 0, min(byte_size(data), @header_budget)))

  defp fragments(boxes, brands) do
    fragments = Enum.map(boxes, &fragment/1)
    valid = Enum.reject(fragments, &is_nil/1)

    ordered =
      if brands && brands.minor_version >= 1, do: Enum.sort_by(valid, & &1.index), else: valid

    {parts, complete, warnings} = contiguous(ordered, 0, [])

    warnings =
      if length(valid) != length(fragments),
        do: [:invalid_fragment_header | warnings],
        else: warnings

    bytes = Enum.sum(Enum.map(parts, &byte_size(&1.payload)))
    data = collect_prefix(parts, @header_budget, [])
    inventory = Enum.map(valid, &Map.delete(&1, :payload))

    {data,
     %{
       codestream_type: :fragmented,
       codestream_bytes: bytes,
       codestream_complete: complete and warnings == [],
       fragments: inventory
     }, warnings}
  end

  defp fragment(%{payload: <<last::1, index::31, data::binary>>, offset: offset}) do
    %{
      index: index,
      last: last == 1,
      box_offset: offset,
      byte_count: byte_size(data),
      payload: data
    }
  end

  defp fragment(_), do: nil

  defp contiguous([], _, parts), do: {Enum.reverse(parts), false, [:missing_final_fragment]}

  defp contiguous([%{index: index, last: true} = part | rest], index, parts) do
    warnings = if rest == [], do: [], else: [:fragments_after_final]
    {Enum.reverse([part | parts]), rest == [], warnings}
  end

  defp contiguous([%{index: index} = part | rest], index, parts),
    do: contiguous(rest, index + 1, [part | parts])

  defp contiguous(_, index, parts),
    do: {Enum.reverse(parts), false, [{:unexpected_fragment_index, index}]}

  defp collect_prefix([], _, acc), do: IO.iodata_to_binary(Enum.reverse(acc))
  defp collect_prefix(_, 0, acc), do: IO.iodata_to_binary(Enum.reverse(acc))

  defp collect_prefix([part | rest], budget, acc) do
    bytes = min(byte_size(part.payload), budget)
    collect_prefix(rest, budget - bytes, [binary_part(part.payload, 0, bytes) | acc])
  end

  defp metadata(boxes) do
    boxes
    |> Enum.reject(&(&1.type in ["JXL ", "ftyp", "jxlc", "jxlp"]))
    |> Enum.reduce({[], [], @max_metadata}, &metadata_entry/2)
    |> finish_metadata()
  end

  defp metadata_entry(box, {entries, warnings, budget}) do
    if box.data_length <= min(budget, @max_payload) do
      raw = :binary.copy(box.payload)
      {details, issues} = decode(box.type, raw)

      entry =
        Map.merge(
          %{type: box.type, offset: box.offset, byte_count: box.data_length, raw: raw},
          details
        )

      {[entry | entries], Enum.map(issues, &{&1, box.offset}) ++ warnings,
       budget - box.data_length}
    else
      entry = Map.take(box, [:type, :offset, :data_length])

      {[Map.put(entry, :omitted, true) | entries],
       [{:metadata_payload_limit, box.offset} | warnings], budget}
    end
  end

  defp finish_metadata({entries, warnings, _}),
    do: {Enum.reverse(entries), Enum.reverse(warnings)}

  defp decode("Exif", <<offset::32, tiff::binary>>) when offset <= byte_size(tiff) do
    result = Exif.parse(binary_part(tiff, offset, byte_size(tiff) - offset))

    case result do
      {:ok, metadata} -> {%{tiff_offset: offset, exif: metadata}, []}
      {:error, reason} -> {%{tiff_offset: offset}, [{:invalid_exif, reason}]}
    end
  end

  defp decode("Exif", _), do: {%{}, [:invalid_exif_offset]}
  defp decode("xml ", data), do: {%{xml: data}, []}
  defp decode("jumb", _), do: {%{kind: :jumbf}, []}
  defp decode("jbrd", _), do: {%{kind: :jpeg_reconstruction}, []}
  defp decode("jxli", data), do: JXLFrameIndex.parse(data)
  defp decode("jxll", <<level>>), do: {%{level: level}, []}
  defp decode("jxll", _), do: {%{}, [:invalid_codestream_level]}

  defp decode("brob", <<type::binary-size(4), data::binary>>),
    do:
      {%{
         compressed_type: :binary.copy(type),
         compressed_byte_count: byte_size(data),
         compression: :brotli
       }, []}

  defp decode("brob", _), do: {%{}, [:invalid_brob_header]}
  defp decode(_, _), do: {%{}, []}
end
