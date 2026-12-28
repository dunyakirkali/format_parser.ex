defmodule FormatParser.Video.ASFObjects do
  @moduledoc """
  Bounded ASF object reader. GUIDs are decoded in Windows mixed-endian order;
  object lengths include their 24-byte headers. Packet bodies are skipped.
  """
  @limit 4096

  # ASF specification §10.1–10.3, object GUID assignments.
  @kinds %{
    "75B22630-668E-11CF-A6D9-00AA0062CE6C" => :header,
    "75B22636-668E-11CF-A6D9-00AA0062CE6C" => :data,
    "33000890-E5B1-11CF-89F4-00A0C90349CB" => :simple_index,
    "D6E229D3-35DA-11D1-9034-00A0C90349BE" => :index,
    "FEB103F8-12AD-4C64-840F-2A1D2F7AD48C" => :media_object_index,
    "3CB73FD0-0C4A-4803-953D-EDF7B6228F0C" => :timecode_index,
    "8CABDCA1-A947-11CF-8EE4-00C00C205365" => :file_properties,
    "B7DC0791-A9B7-11CF-8EE6-00C00C205365" => :stream_properties,
    "5FBF03B5-A92E-11CF-8EE3-00C00C205365" => :header_extension,
    "86D15240-311D-11D0-A3A4-00A0C90348F6" => :codec_list,
    "1EFB1A30-0B62-11D0-A39B-00A0C90348F6" => :script_commands,
    "F487CD01-A951-11CF-8EE6-00C00C205365" => :markers,
    "D6E229DC-35DA-11D1-9034-00A0C90349BE" => :bitrate_mutual_exclusion,
    "75B22635-668E-11CF-A6D9-00AA0062CE6C" => :error_correction,
    "75B22633-668E-11CF-A6D9-00AA0062CE6C" => :content_description,
    "D2D0A440-E307-11D2-97F0-00A0C95EA850" => :extended_content_description,
    "2211B3FA-BD23-11D2-B4B7-00A0C955FC6E" => :content_branding,
    "7BF875CE-468D-11D1-8D82-006097C9A2B2" => :stream_bitrates,
    "2211B3FB-BD23-11D2-B4B7-00A0C955FC6E" => :content_encryption,
    "298AE614-2622-4C17-B935-DAE07EE9289C" => :extended_content_encryption,
    "2211B3FC-BD23-11D2-B4B7-00A0C955FC6E" => :digital_signature,
    "1806D474-CADF-4509-A4BA-9AABCB96AAE8" => :padding,
    "14E6A5CB-C672-4332-8399-A96952065B5A" => :extended_stream_properties,
    "A08649CF-4775-4670-8A16-6E35357566CD" => :advanced_mutual_exclusion,
    "D1465A40-5A79-4338-B71B-E36B8FD6C249" => :group_mutual_exclusion,
    "D4FED15B-88D3-454F-81F0-ED5C45999E24" => :stream_prioritization,
    "A69609E6-517B-11D2-B6AF-00C04FD908E9" => :bandwidth_sharing,
    "7C4346A9-EFE0-4BFC-B229-393EDE415C85" => :language_list,
    "C5F8CBEA-5BAF-4877-8467-AA8C44FA4CCA" => :metadata,
    "44231C94-9498-49D1-A141-1D134E457054" => :metadata_library,
    "D6E229DF-35DA-11D1-9034-00A0C90349BE" => :index_parameters,
    "6B203BAD-3F11-48E4-ACA8-D7613DE2CFA7" => :media_object_index_parameters,
    "F55E496D-9797-4B5D-8C8B-604DFE9BFB24" => :timecode_index_parameters,
    "26F18B5D-4584-47EC-9F5F-0E651F0452C9" => :compatibility,
    "43058533-6981-49E6-9B74-AD12CB86D58C" => :advanced_content_encryption
  }

  @doc "Reads an ordered tree of ASF objects, keeping only the fixed Data Object header."
  @spec read(binary()) :: %{objects: [map()], complete: boolean()}
  def read(data) do
    {objects, _, complete} = scan(data, 0, @limit, 0, [], true)
    %{objects: objects, complete: complete}
  end

  @doc "Converts a 16-byte ASF GUID into its canonical uppercase representation."
  @spec guid(binary()) :: binary()
  def guid(<<a::little-32, b::little-16, c::little-16, d::binary-size(2), e::binary-size(6)>>) do
    <<a::32, b::16, c::16, d::binary, e::binary>>
    |> Base.encode16()
    |> split_guid()
  end

  defp split_guid(
         <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4),
           e::binary-size(12)>>
       ),
       do: Enum.join([a, b, c, d, e], "-")

  @doc "Returns the ASF object kind for a binary GUID."
  @spec kind(binary()) :: atom()
  def kind(id), do: Map.get(@kinds, guid(id), :unknown)

  defp scan(<<>>, _, budget, _, acc, complete), do: {Enum.reverse(acc), budget, complete}
  defp scan(_, _, 0, _, acc, _), do: {Enum.reverse(acc), 0, false}

  # Broadcast ASF permits a zero-sized Data Object with no known end.
  defp scan(
         <<0x75B22636::little-32, 0x668E::little-16, 0x11CF::little-16, 0xA6D900AA0062CE6C::64,
           0::little-64, tail::binary>>,
         offset,
         budget,
         _,
         acc,
         _
       ) do
    node = %{
      guid: "75B22636-668E-11CF-A6D9-00AA0062CE6C",
      kind: :data,
      offset: offset,
      data_offset: offset + 24,
      size: 0,
      available_size: 24 + byte_size(tail),
      complete: false,
      children: [],
      payload: binary_part(tail, 0, min(26, byte_size(tail))),
      structure: nil
    }

    {Enum.reverse([node | acc]), budget - 1, false}
  end

  defp scan(
         <<id::binary-size(16), size::little-64, tail::binary>>,
         offset,
         budget,
         depth,
         acc,
         complete
       )
       when size >= 24 do
    available = min(size - 24, byte_size(tail))
    <<data::binary-size(^available), rest::binary>> = tail
    type = kind(id)

    {value, children, payload, remaining, body_complete} =
      body(type, data, offset + 24, budget - 1, depth)

    node = %{
      guid: guid(id),
      kind: type,
      offset: offset,
      data_offset: offset + 24,
      size: size,
      available_size: 24 + available,
      complete: available == size - 24 and body_complete,
      children: children,
      payload: payload,
      structure: value
    }

    scan(rest, offset + size, remaining, depth, [node | acc], complete and node.complete)
  end

  defp scan(_, _, budget, _, acc, _), do: {Enum.reverse(acc), budget, false}

  defp body(
         :header,
         <<count::little-32, reserved1, reserved2, data::binary>>,
         offset,
         budget,
         depth
       )
       when depth < 8 do
    {children, remaining, complete} = scan(data, offset + 6, budget, depth + 1, [], true)

    {%{declared_count: count, reserved: {reserved1, reserved2}}, children, <<>>, remaining,
     complete and length(children) == count}
  end

  defp body(
         :header_extension,
         <<reserved::binary-size(16), field::little-16, size::little-32, data::binary>>,
         offset,
         budget,
         depth
       )
       when depth < 8 do
    available = min(size, byte_size(data))

    {children, remaining, complete} =
      scan(binary_part(data, 0, available), offset + 22, budget, depth + 1, [], true)

    {%{reserved_guid: guid(reserved), reserved: field, declared_data_size: size}, children, <<>>,
     remaining, complete and available == size}
  end

  defp body(type, _, _, budget, _) when type in [:header, :header_extension],
    do: {nil, [], <<>>, budget, false}

  defp body(:data, data, _, budget, _),
    do: {nil, [], binary_part(data, 0, min(26, byte_size(data))), budget, byte_size(data) >= 26}

  defp body(:padding, _, _, budget, _), do: {nil, [], <<>>, budget, true}
  defp body(_, data, _, budget, _), do: {nil, [], data, budget, true}
end
