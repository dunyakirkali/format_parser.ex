defmodule FormatParser.Video.ASF do
  @moduledoc """
  Windows Media / Advanced Systems Format container metadata. Media packets
  are never decoded, index offsets never followed, and metadata URLs and
  script commands remain inert data.
  """
  import Bitwise
  alias FormatParser.Video
  alias FormatParser.Video.{ASFIndexes, ASFMetadata, ASFObjects, ASFStreams}

  @signature <<0x3026B275::32, 0x8E66::16, 0xCF11::16, 0xA6D900AA0062CE6C::64>>
  @budget 8 * 1024 * 1024
  @indexes [
    :simple_index,
    :index,
    :media_object_index,
    :timecode_index,
    :index_parameters,
    :media_object_index_parameters,
    :timecode_index_parameters
  ]

  @doc "Extracts WMV/ASF metadata, preserving the existing WMV format atom."
  @spec parse(binary()) :: Video.t() | {:error, binary()}
  def parse(<<@signature, _::binary>> = file) do
    %{objects: objects, complete: complete} = ASFObjects.read(file)
    {decoded, _} = Enum.map_reduce(objects, @budget, &decode/2)
    nodes = flatten(decoded)
    properties = first(nodes, :file_properties) || %{}
    languages = first(nodes, :language_list) || %{}
    streams = streams(nodes, languages)

    primary = primary_visual(streams)

    format = primary[:format] || %{}

    %Video{
      format: :wmv,
      width_px: positive(format[:width_px]),
      height_px: positive(format[:height_px]),
      intrinsics: %{
        file_properties: properties,
        streams: streams,
        primary_video_stream: primary[:number],
        language_list: languages,
        content_description: first(nodes, :content_description),
        tags: tags(nodes),
        codecs: first(nodes, :codec_list),
        markers: first(nodes, :markers),
        script_commands: first(nodes, :script_commands),
        data_object: data_object(nodes),
        indexes: Enum.filter(nodes, &(&1.kind in @indexes)),
        encrypted: encrypted?(streams, nodes),
        objects: decoded,
        complete: structure_complete?(objects, complete),
        metadata_complete:
          structure_complete?(objects, complete) and Enum.all?(nodes, &metadata_complete?/1),
        duration_seconds: properties[:duration_seconds]
      }
    }
  end

  def parse(file) when byte_size(file) >= 4 and byte_size(file) < 16 do
    if binary_part(@signature, 0, byte_size(file)) == file,
      do: %Video{format: :wmv, intrinsics: %{complete: false, metadata_complete: false}},
      else: {:error, file}
  end

  def parse(file), do: {:error, file}

  defp primary_visual(streams) do
    visual = Enum.filter(streams, &(&1.type in [:video, :jfif, :degradable_jpeg]))

    Enum.find(visual, &(&1.type == :video and not &1[:hidden])) ||
      Enum.find(visual, &(not &1[:hidden])) || List.first(visual) || %{}
  end

  defp encrypted?(streams, nodes) do
    Enum.any?(streams, & &1[:encrypted]) or
      Enum.any?(
        nodes,
        &(&1.kind in [
            :content_encryption,
            :extended_content_encryption,
            :advanced_content_encryption
          ])
      )
  end

  defp structure_complete?(objects, complete) do
    complete and Enum.any?(objects, &(&1.kind == :header)) and
      Enum.any?(objects, &(&1.kind == :data))
  end

  defp metadata_complete?(node) do
    not node.metadata_limited and (node.value || %{})[:complete] != false
  end

  defp data_object(nodes) do
    case Enum.find(nodes, &(&1.kind == :data)) do
      %{value: value} = node when is_map(value) ->
        Map.merge(value, %{
          packet_data_offset: node.offset + 50,
          packet_data_available_size: max(0, node.available_size - 50),
          declared_object_size: node.size,
          complete: node.complete
        })

      _ ->
        nil
    end
  end

  defp decode(node, budget) do
    {children, budget} = Enum.map_reduce(node.children, budget, &decode/2)
    size = byte_size(node.payload)
    {value, remaining, limited} = decode_value(node, size, budget)

    {node
     |> Map.drop([:payload, :structure])
     |> Map.merge(%{children: children, value: value, metadata_limited: limited}), remaining}
  end

  defp decode_value(%{kind: type, structure: value}, _, budget)
       when type in [:header, :header_extension],
       do: {value, budget, false}

  defp decode_value(%{complete: false, kind: type}, _, budget) when type != :data,
    do: {nil, budget, false}

  defp decode_value(%{kind: kind}, size, budget) when size > budget and kind not in @indexes,
    do: {nil, budget, true}

  defp decode_value(%{kind: kind, payload: data}, size, budget) when kind in @indexes do
    cost = min(size, 524_288)

    if cost <= budget,
      do: {ASFIndexes.decode(kind, data), budget - cost, false},
      else: {nil, budget, true}
  end

  defp decode_value(%{kind: kind, payload: data}, size, budget) when size <= 1_048_576,
    do: {value(kind, data), budget - size, false}

  defp decode_value(_, _, budget), do: {nil, budget, true}

  defp value(:file_properties, data), do: file_properties(data)
  defp value(:stream_properties, data), do: ASFStreams.stream(data)
  defp value(:extended_stream_properties, data), do: ASFStreams.extended(data)

  defp value(:data, <<id::binary-size(16), count::little-64, a, b>>),
    do: %{file_id: ASFObjects.guid(id), declared_packet_count: count, reserved: {a, b}}

  defp value(:data, _), do: nil
  defp value(kind, data), do: ASFMetadata.decode(kind, data)

  defp file_properties(
         <<id::binary-size(16), size::little-64, creation::little-64, packets::little-64,
           play::little-64, send::little-64, preroll::little-64, flags::little-32, min::little-32,
           max::little-32, bitrate::little-32, _::binary>>
       ) do
    broadcast = (flags &&& 1) != 0

    %{
      file_id: ASFObjects.guid(id),
      declared_file_size: size,
      creation_date_100ns: creation,
      creation_date_utc: if(not broadcast, do: datetime(creation)),
      declared_packet_count: packets,
      play_duration_100ns: play,
      send_duration_100ns: send,
      preroll_ms: preroll,
      flags: flags,
      broadcast: broadcast,
      seekable: (flags &&& 2) != 0,
      minimum_packet_size: min,
      maximum_packet_size: max,
      maximum_bitrate: bitrate,
      duration_seconds:
        if(not broadcast and play >= preroll * 10_000, do: (play - preroll * 10_000) / 10_000_000)
    }
  end

  defp file_properties(_), do: nil

  defp datetime(ticks) do
    case DateTime.from_unix(div(ticks, 10) - 11_644_473_600_000_000, :microsecond) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp streams(nodes, languages) do
    extended = values(nodes, :extended_stream_properties)
    basic = values(nodes, :stream_properties) |> Enum.map(&Map.put(&1, :hidden, false))

    hidden =
      extended
      |> Enum.map(& &1[:embedded_stream])
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&Map.put(&1, :hidden, true))

    bitrates = first(nodes, :stream_bitrates) || %{}
    priorities = first(nodes, :stream_prioritization) || %{}
    tags = tags(nodes) |> Enum.group_by(& &1[:stream_number])

    (basic ++ hidden)
    |> Enum.uniq_by(& &1.number)
    |> Enum.map(fn stream ->
      ext = Enum.find(extended, &(&1.number == stream.number))
      rate = Enum.find(bitrates[:records] || [], &(&1.number == stream.number))
      priority = Enum.find(priorities[:records] || [], &(&1.number == stream.number))
      language = if ext, do: Enum.at(languages[:records] || [], ext.language_index)

      stream_tags = Map.get(tags, stream.number, [])

      Map.merge(stream, %{
        extended: ext,
        average_bitrate: rate && rate.average_bitrate,
        priority: priority,
        language: language,
        tags: stream_tags,
        pixel_aspect_ratio: pixel_aspect_ratio(stream_tags)
      })
    end)
  end

  defp pixel_aspect_ratio(tags) do
    x = Enum.find_value(tags, fn t -> if t.name == "AspectRatioX", do: t.value end)
    y = Enum.find_value(tags, fn t -> if t.name == "AspectRatioY", do: t.value end)
    if is_integer(x) and x > 0 and is_integer(y) and y > 0, do: {x, y}
  end

  defp tags(nodes) do
    nodes
    |> Enum.filter(&(&1.kind in [:extended_content_description, :metadata, :metadata_library]))
    |> Enum.flat_map(fn node -> (node.value || %{}) |> Map.get(:records, []) end)
  end

  defp flatten(nodes),
    do:
      Enum.flat_map(nodes, fn node -> [Map.delete(node, :children) | flatten(node.children)] end)

  defp values(nodes, kind),
    do: nodes |> Enum.filter(&(&1.kind == kind and is_map(&1.value))) |> Enum.map(& &1.value)

  defp first(nodes, kind), do: List.first(values(nodes, kind))
  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_), do: nil
end
