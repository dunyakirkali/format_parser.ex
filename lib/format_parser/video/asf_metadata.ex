defmodule FormatParser.Video.ASFMetadata do
  @moduledoc """
  Typed ASF content descriptors, scoped metadata, codecs, languages, markers,
  script commands and declared stream relationships. No commands are executed.
  """
  import Bitwise
  import FormatParser.Video.ASFBinary, only: [raw: 1, records: 3, take: 2, text: 1]
  alias FormatParser.Video.ASFObjects

  @doc "Decodes a known ASF metadata object or keeps a bounded opaque prefix."
  @spec decode(atom(), binary()) :: map() | nil
  def decode(
        :content_description,
        <<a::little-16, b::little-16, c::little-16, d::little-16, e::little-16, data::binary>>
      ) do
    with {:ok, title, rest} <- take(data, a),
         {:ok, author, rest} <- take(rest, b),
         {:ok, copyright, rest} <- take(rest, c),
         {:ok, description, rest} <- take(rest, d),
         {:ok, rating, _} <- take(rest, e) do
      %{
        title: text(title),
        author: text(author),
        copyright: text(copyright),
        description: text(description),
        rating: text(rating)
      }
    else
      _ -> nil
    end
  end

  def decode(:extended_content_description, <<count::little-16, data::binary>>) do
    {value, _} = records(data, count, &descriptor/1)
    value
  end

  def decode(kind, <<count::little-16, data::binary>>)
      when kind in [:metadata, :metadata_library] do
    {value, _} = records(data, count, &scoped_descriptor(&1, kind))
    value
  end

  def decode(:codec_list, <<reserved::binary-size(16), count::little-32, data::binary>>) do
    {value, _} = records(data, count, &codec/1)
    Map.put(value, :reserved_guid, ASFObjects.guid(reserved))
  end

  def decode(:language_list, <<count::little-16, data::binary>>) do
    {value, _} = records(data, count, &language/1)
    value
  end

  def decode(:stream_bitrates, <<count::little-16, data::binary>>) do
    {value, _} = records(data, count, &bitrate/1)
    value
  end

  def decode(:stream_prioritization, <<count::little-16, data::binary>>) do
    {value, _} = records(data, count, &priority/1)
    value
  end

  def decode(kind, <<guid::binary-size(16), count::little-16, data::binary>>)
      when kind in [:bitrate_mutual_exclusion, :advanced_mutual_exclusion] do
    {value, _} = records(data, count, &stream_number/1)
    Map.put(value, :exclusion_guid, ASFObjects.guid(guid))
  end

  def decode(:group_mutual_exclusion, <<guid::binary-size(16), count::little-16, data::binary>>) do
    {value, _} = records(data, count, &stream_group/1)
    Map.put(value, :exclusion_guid, ASFObjects.guid(guid))
  end

  def decode(
        :bandwidth_sharing,
        <<guid::binary-size(16), rate::little-32, buffer::little-32, count::little-16,
          data::binary>>
      ) do
    {value, _} = records(data, count, &stream_number/1)

    Map.merge(value, %{
      sharing_guid: ASFObjects.guid(guid),
      data_bitrate: rate,
      buffer_size: buffer
    })
  end

  def decode(
        :script_commands,
        <<reserved::binary-size(16), count::little-16, type_count::little-16, data::binary>>
      ) do
    {types, tail} = records(data, type_count, &wide_string/1)

    {commands, _} =
      if types.complete,
        do: records(tail, count, &command/1),
        else: {%{declared_count: count, complete: false, records: []}, <<>>}

    %{reserved_guid: ASFObjects.guid(reserved), types: types, commands: commands}
  end

  def decode(
        :markers,
        <<reserved::binary-size(16), count::little-32, _::little-16, size::little-16,
          data::binary>>
      ) do
    case take(data, size) do
      {:ok, name, tail} ->
        {value, _} = records(tail, count, &marker/1)
        Map.merge(value, %{reserved_guid: ASFObjects.guid(reserved), name: text(name)})

      _ ->
        nil
    end
  end

  def decode(:content_branding, <<type::little-32, size::little-32, data::binary>>) do
    with {:ok, _, tail} <- take(data, size),
         {:ok, banner, rest} <- byte_string(tail),
         {:ok, copyright, _} <- byte_string(rest) do
      %{banner_type: type, banner_size: size, banner_url: banner, copyright_url: copyright}
    else
      _ -> nil
    end
  end

  def decode(kind, data)
      when kind in [
             :content_encryption,
             :extended_content_encryption,
             :advanced_content_encryption,
             :digital_signature
           ],
      do: %{size: byte_size(data), protected: true}

  def decode(:padding, _), do: nil
  def decode(_, data), do: %{raw: raw(data)}

  defp descriptor(<<size::little-16, data::binary>>) do
    with {:ok, name, <<type::little-16, length::little-16, tail::binary>>} <- take(data, size),
         {:ok, value, rest} <- take(tail, length) do
      {:ok, tag(name, type, value, :extended_content_description), rest}
    else
      _ -> :error
    end
  end

  defp descriptor(_), do: :error

  defp scoped_descriptor(
         <<language::little-16, stream::little-16, size::little-16, type::little-16,
           length::little-32, data::binary>>,
         kind
       ) do
    with {:ok, name, tail} <- take(data, size),
         {:ok, value, rest} <- take(tail, length) do
      record = tag(name, type, value, kind)

      {:ok,
       Map.merge(record, %{
         stream_number: stream,
         language_index: if(kind == :metadata_library, do: language),
         reserved: if(kind == :metadata, do: language)
       }), rest}
    else
      _ -> :error
    end
  end

  defp scoped_descriptor(_, _), do: :error

  defp tag(name, type, value, kind) do
    name = text(name)
    %{name: name, data_type: type, size: byte_size(value), value: typed(type, value, kind, name)}
  end

  defp typed(0, data, _, _), do: text(data)
  defp typed(1, data, _, "WM/Picture"), do: picture(data)
  defp typed(1, data, _, _), do: raw(data)

  defp typed(2, <<value::little-32>>, :extended_content_description, _) when value in [0, 1],
    do: value == 1

  defp typed(2, <<value::little-16>>, kind, _)
       when kind in [:metadata, :metadata_library] and value in [0, 1], do: value == 1

  defp typed(3, <<value::little-32>>, _, _), do: value
  defp typed(4, <<value::little-64>>, _, _), do: value
  defp typed(5, <<value::little-16>>, _, _), do: value
  defp typed(6, <<value::binary-size(16)>>, :metadata_library, _), do: ASFObjects.guid(value)
  defp typed(_, data, _, _), do: %{invalid_or_unknown: true, raw: raw(data)}

  defp picture(<<type, size::little-32, data::binary>>) do
    with {:ok, mime, tail} <- terminated(data, 0),
         {:ok, description, image} <- terminated(tail, 0) do
      %{
        picture_type: type,
        mime_type: mime,
        description: description,
        image_size: size,
        available_size: min(size, byte_size(image)),
        complete: size <= byte_size(image)
      }
    else
      _ -> %{picture_type: type, image_size: size, complete: false}
    end
  end

  defp picture(_), do: %{complete: false}

  defp terminated(data, count) when count <= 8192 and byte_size(data) >= count + 2 do
    case binary_part(data, count, 2) do
      <<0, 0>> ->
        {:ok, text(binary_part(data, 0, count)),
         binary_part(data, count + 2, byte_size(data) - count - 2)}

      _ ->
        terminated(data, count + 2)
    end
  end

  defp terminated(_, _), do: :error

  defp codec(<<type::little-16, data::binary>>) do
    with {:ok, name, tail} <- wide_string(data),
         {:ok, description, <<size::little-16, tail::binary>>} <- wide_string(tail),
         {:ok, information, rest} <- take(tail, size) do
      {:ok, %{type: type, name: name, description: description, information: raw(information)},
       rest}
    else
      _ -> :error
    end
  end

  defp codec(_), do: :error

  defp wide_string(<<chars::little-16, data::binary>>) do
    with {:ok, value, rest} <- take(data, chars * 2), do: {:ok, text(value), rest}
  end

  defp wide_string(_), do: :error

  defp byte_string(<<size::little-32, data::binary>>) do
    with {:ok, value, rest} <- take(data, size),
         do: {:ok, if(size <= 4096, do: :binary.copy(value)), rest}
  end

  defp byte_string(_), do: :error

  defp language(<<size, data::binary>>) do
    with {:ok, value, rest} <- take(data, size), do: {:ok, text(value), rest}
  end

  defp language(_), do: :error

  defp bitrate(<<flags::little-16, rate::little-32, tail::binary>>),
    do: {:ok, %{number: flags &&& 0x7F, flags: flags, average_bitrate: rate}, tail}

  defp bitrate(_), do: :error

  defp priority(<<number::little-16, flags::little-16, data::binary>>),
    do: {:ok, %{number: number, flags: flags, mandatory: (flags &&& 1) != 0}, data}

  defp priority(_), do: :error
  defp stream_number(<<number::little-16, data::binary>>), do: {:ok, number, data}
  defp stream_number(_), do: :error

  defp stream_group(<<count::little-16, rest::binary>>) when count <= 256 do
    {value, tail} = records(rest, count, &stream_number/1)
    if value.complete, do: {:ok, value, tail}, else: :error
  end

  defp stream_group(_), do: :error

  defp command(<<time::little-32, type::little-16, data::binary>>) do
    with {:ok, value, tail} <- wide_string(data),
         do: {:ok, %{presentation_time_ms: time, type_index: type, command: value}, tail}
  end

  defp command(_), do: :error

  defp marker(<<offset::little-64, time::little-64, length::little-16, rest::binary>>)
       when length >= 12 do
    with {:ok, <<send_time::little-32, flags::little-32, chars::little-32, data::binary>>, tail} <-
           take(rest, length),
         {:ok, description, _} <- take(data, chars * 2) do
      {:ok,
       %{
         offset: offset,
         presentation_time_100ns: time,
         send_time_ms: send_time,
         flags: flags,
         description: text(description)
       }, tail}
    else
      _ -> :error
    end
  end

  defp marker(_), do: :error
end
