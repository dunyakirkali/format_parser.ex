defmodule FormatParser.Archive.SevenZipFiles do
  @moduledoc "Inert file inventory from 7z FilesInfo vectors and main substream descriptors."
  import Bitwise
  import FormatParser.Archive.SevenZipFields
  alias FormatParser.Archive.ZIPFields

  @doc "Parses a bounded file property inventory."
  @spec parse(binary()) :: {:ok, map(), binary()} | :error
  def parse(bytes) do
    with {:ok, count, rest} <- limited(bytes, 8192),
         {:ok, props, tail} <- properties(rest),
         {:ok, empty} <- bitmap(props, 14, count),
         empties = Enum.count(empty, & &1),
         {:ok, empty_file} <- bitmap(props, 15, empties),
         {:ok, anti} <- bitmap(props, 16, empties),
         {:ok, fields} <- metadata(props, count) do
      {:ok,
       %{
         count: count,
         empty: empty,
         empty_file: empty_file,
         anti: anti,
         fields: fields,
         properties: descriptors(props, count)
       }, tail}
    else
      _ -> :error
    end
  end

  @doc "Associates named entries with logical substreams, without opening payloads."
  @spec entries(map() | nil, map() | nil) :: {:ok, list()} | :error
  def entries(nil, _), do: {:ok, []}

  def entries(files, streams) do
    substreams = logical_streams(streams)

    with {:ok, flags} <- flags(files.empty, files.empty_file, files.anti, []),
         {:ok, entries, []} <-
           associate(flags, fields_by_file(files.fields, files.count), substreams, []) do
      {:ok, entries}
    else
      _ -> :error
    end
  end

  defp logical_streams(nil), do: []

  defp logical_streams(streams) do
    Enum.flat_map(streams.folders, fn folder ->
      compressed = if length(folder.substreams) == 1, do: folder.compressed_size
      methods = Enum.map(folder.coders, & &1.method)

      Enum.map(folder.substreams, fn stream ->
        Map.merge(stream, %{
          folder_index: folder.index,
          encrypted: folder.encrypted,
          methods: methods,
          compressed_size: compressed
        })
      end)
    end)
  end

  defp fields_by_file(fields, count) do
    keys = Map.keys(fields)
    rows = Enum.map(keys, &Map.fetch!(fields, &1))

    if keys == [] do
      List.duplicate(%{}, count)
    else
      Enum.map(Enum.zip(rows), fn tuple -> Map.new(Enum.zip(keys, Tuple.to_list(tuple))) end)
    end
  end

  defp flags([], [], [], acc), do: {:ok, Enum.reverse(acc)}

  defp flags([false | rest], files, anti, acc),
    do: flags(rest, files, anti, [%{empty_stream: false, empty_file: false, anti: false} | acc])

  defp flags([true | rest], [file | files], [item | anti], acc),
    do: flags(rest, files, anti, [%{empty_stream: true, empty_file: file, anti: item} | acc])

  defp flags(_, _, _, _), do: :error

  defp associate([], [], streams, acc), do: {:ok, Enum.reverse(acc), streams}

  defp associate([%{empty_stream: true} = flags | rest], [fields | remaining], streams, acc) do
    entry =
      entry(fields, flags, %{
        size: 0,
        crc32: nil,
        folder_index: nil,
        compressed_size: 0,
        encrypted: false,
        methods: []
      })

    associate(rest, remaining, streams, [entry | acc])
  end

  defp associate([flags | rest], [fields | remaining], [stream | streams], acc) do
    associate(rest, remaining, streams, [entry(fields, flags, stream) | acc])
  end

  defp associate(_, _, _, _), do: :error

  defp entry(fields, flags, stream) do
    attrs = Map.get(fields, :attributes)
    name = Map.get(fields, :name)

    Map.merge(
      Map.merge(fields, flags),
      Map.merge(stream, %{
        kind: kind(attrs, flags),
        path_issues: if(name, do: ZIPFields.path_issues(name), else: []),
        crc_verified: false,
        unix_mode: unix_mode(attrs),
        compression_ratio: ZIPFields.ratio(stream.compressed_size, stream.size)
      })
    )
  end

  defp kind(_, %{anti: true}), do: :anti

  defp kind(attrs, _)
       when is_integer(attrs) and band(bsr(attrs, 16), 0xF000) == 0xA000 and
              band(attrs, 0x8000) != 0,
       do: :symlink

  defp kind(attrs, _) when is_integer(attrs) and band(attrs, 16) != 0, do: :directory
  defp kind(_, %{empty_stream: true, empty_file: false}), do: :directory
  defp kind(_, _), do: :file
  defp unix_mode(attrs) when is_integer(attrs) and band(attrs, 0x8000) != 0, do: bsr(attrs, 16)
  defp unix_mode(_), do: nil

  defp bitmap(props, id, count) do
    case Map.fetch(props, id) do
      :error ->
        {:ok, List.duplicate(false, count)}

      {:ok, bytes} ->
        case bits(bytes, count) do
          {:ok, bits, <<>>} -> {:ok, bits}
          _ -> :error
        end
    end
  end

  defp metadata(props, count) do
    fields = [
      {17, :name, &names/2},
      {18, :created_at, &times/2},
      {19, :accessed_at, &times/2},
      {20, :modified_at, &times/2},
      {21, :attributes, &attributes/2},
      {24, :start_position, &positions/2}
    ]

    Enum.reduce_while(fields, {:ok, %{}}, fn {id, key, decoder}, {:ok, acc} ->
      case decode_field(Map.get(props, id), count, decoder) do
        {:ok, values} -> {:cont, {:ok, Map.put(acc, key, values)}}
        _ -> {:halt, :error}
      end
    end)
  end

  defp decode_field(nil, count, _), do: {:ok, List.duplicate(nil, count)}
  defp decode_field(bytes, count, decoder), do: decoder.(bytes, count)

  defp names(<<0, rest::binary>>, count), do: names(rest, count, [], [], 0)
  defp names(<<1, rest::binary>>, count), do: external_nil(rest, count)
  defp names(_, _), do: :error
  defp names(<<>>, 0, [], names, _), do: {:ok, Enum.reverse(names)}

  defp names(<<0, 0, rest::binary>>, count, units, names, _) when count > 0 do
    text =
      :unicode.characters_to_binary(
        IO.iodata_to_binary(Enum.reverse(units)),
        {:utf16, :little},
        :utf8
      )

    if is_binary(text), do: names(rest, count - 1, [], [text | names], 0), else: :error
  end

  defp names(<<unit::binary-size(2), rest::binary>>, count, units, names, size)
       when count > 0 and size < 4096,
       do: names(rest, count, [unit | units], names, size + 1)

  defp names(_, _, _, _, _), do: :error

  defp times(bytes, count) do
    with {:ok, values} <- values_property(bytes, count, 8),
         do: {:ok, Enum.map(values, &if(is_nil(&1), do: nil, else: ZIPFields.filetime(&1)))}
  end

  defp attributes(bytes, count), do: values_property(bytes, count, 4)
  defp positions(bytes, count), do: values_property(bytes, count, 8)

  defp values_property(bytes, count, width) do
    with {:ok, flags, rest} <- defined(bytes, count),
         do: external_values(rest, count, flags, width)
  end

  defp external_values(<<0, rest::binary>>, _, flags, width) do
    case values(rest, flags, width) do
      {:ok, values, <<>>} -> {:ok, values}
      _ -> :error
    end
  end

  defp external_values(<<1, rest::binary>>, count, _, _), do: external_nil(rest, count)
  defp external_values(_, _, _, _), do: :error

  defp external_nil(rest, count) do
    case uint(rest) do
      {:ok, _, <<>>} -> {:ok, List.duplicate(nil, count)}
      _ -> :error
    end
  end

  defp descriptors(props, count) do
    Enum.map(Enum.sort(props), fn {id, bytes} ->
      %{id: id, size: byte_size(bytes), external: external?(id, bytes, count)}
    end)
  end

  defp external?(17, <<1, _::binary>>, _), do: true

  defp external?(id, bytes, count) when id in [18, 19, 20, 21, 24] do
    match?({:ok, _, <<1, _::binary>>}, defined(bytes, count))
  end

  defp external?(_, _, _), do: false
end
