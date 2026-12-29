defmodule FormatParser.Archive.SevenZipStreams do
  @moduledoc "Bounded 7z packed streams, folder graphs, and substream sizes/digests."
  import FormatParser.Archive.SevenZipFields
  alias FormatParser.Archive.SevenZipFolder

  @doc "Reads an ordered StreamsInfo block."
  @spec parse(binary()) :: {:ok, map(), binary()} | :error
  def parse(bytes) do
    with {:ok, pack, rest} <- pack(bytes),
         {:ok, folders, rest} <- unpack(rest),
         {:ok, folders, tail} <- substreams(rest, folders),
         <<0, tail::binary>> <- tail,
         {:ok, folders} <- bind_packs(folders, pack.streams, 0, []) do
      {:ok,
       %{
         pack_position: pack.position,
         packed_streams: pack.streams,
         folders: folders,
         solid: Enum.any?(folders, &(length(&1.substreams) > 1)),
         encrypted: Enum.any?(folders, & &1.encrypted)
       }, tail}
    else
      _ -> :error
    end
  end

  defp pack(<<6, rest::binary>>) do
    with {:ok, pos, rest} <- uint(rest),
         {:ok, count, <<9, rest::binary>>} <- limited(rest, 8192),
         {:ok, sizes, rest} <- vector(rest, count, &uint/1),
         {:ok, crc, <<0, tail::binary>>} <- optional_crc(rest, count) do
      {streams, _} =
        Enum.map_reduce(Enum.zip(sizes, crc), pos + 32, fn {size, digest}, offset ->
          {%{offset: offset, size: size, crc32: digest, crc_verified: false}, offset + size}
        end)

      {:ok, %{position: pos, streams: streams}, tail}
    else
      _ -> :error
    end
  end

  defp pack(bytes), do: {:ok, %{position: nil, streams: []}, bytes}

  defp unpack(<<7, 11, rest::binary>>) do
    with {:ok, count, <<0, rest::binary>>} <- limited(rest, 1024),
         {:ok, folders, <<12, rest::binary>>} <- vector(rest, count, &SevenZipFolder.parse/1),
         {:ok, folders, rest} <- unpack_sizes(rest, folders, []),
         {:ok, crc, <<0, tail::binary>>} <- optional_crc(rest, count) do
      {:ok, Enum.zip_with(folders, crc, &Map.put(&1, :crc32, &2)), tail}
    else
      _ -> :error
    end
  end

  defp unpack(<<7, _::binary>>), do: :error
  defp unpack(bytes), do: {:ok, [], bytes}

  defp unpack_sizes(data, [], acc), do: {:ok, Enum.reverse(acc), data}

  defp unpack_sizes(data, [folder | folders], acc) do
    with {:ok, sizes, rest} <- vector(data, folder.output_streams, &uint/1) do
      folder =
        Map.merge(folder, %{
          output_sizes: sizes,
          uncompressed_size: Enum.at(sizes, folder.final_output_index)
        })

      unpack_sizes(rest, folders, [folder | acc])
    end
  end

  defp optional_crc(<<10, rest::binary>>, count), do: digests(rest, count)
  defp optional_crc(rest, count), do: {:ok, List.duplicate(nil, count), rest}

  defp substreams(<<8, rest::binary>>, folders) do
    with {:ok, counts, rest} <- counts(rest, length(folders)),
         true <- Enum.sum(counts) <= 8192,
         {:ok, sizes, rest} <- sizes(rest, Enum.zip(folders, counts)),
         digest_count = digest_count(folders, counts),
         {:ok, crc, <<0, tail::binary>>} <- optional_crc(rest, digest_count),
         {:ok, folders, []} <- assign_substreams(Enum.zip(folders, sizes), crc, []) do
      {:ok, folders, tail}
    else
      _ -> :error
    end
  end

  defp substreams(rest, folders) do
    {:ok,
     Enum.map(folders, fn f ->
       Map.put(f, :substreams, [%{size: f.uncompressed_size, crc32: f.crc32}])
     end), rest}
  end

  defp counts(<<13, rest::binary>>, count), do: vector(rest, count, &limited(&1, 8192))
  defp counts(rest, count), do: {:ok, List.duplicate(1, count), rest}

  defp sizes(<<9, rest::binary>>, folders), do: sub_sizes(rest, folders, [])

  defp sizes(rest, folders) do
    if Enum.all?(folders, fn {_, count} -> count <= 1 end) do
      {:ok, Enum.map(folders, fn {f, count} -> List.duplicate(f.uncompressed_size, count) end),
       rest}
    else
      :error
    end
  end

  defp sub_sizes(data, [], acc), do: {:ok, Enum.reverse(acc), data}
  defp sub_sizes(data, [{_, 0} | rest], acc), do: sub_sizes(data, rest, [[] | acc])

  defp sub_sizes(data, [{folder, count} | folders], acc) do
    with {:ok, sizes, rest} <- vector(data, count - 1, &uint/1),
         last when last >= 0 <- folder.uncompressed_size - Enum.sum(sizes) do
      sub_sizes(rest, folders, [sizes ++ [last] | acc])
    else
      _ -> :error
    end
  end

  defp digest_count(folders, counts) do
    Enum.zip_reduce(folders, counts, 0, fn folder, count, acc ->
      acc + if(count == 1 and not is_nil(folder.crc32), do: 0, else: count)
    end)
  end

  defp assign_substreams([], crc, acc), do: {:ok, Enum.reverse(acc), crc}

  defp assign_substreams([{%{crc32: crc} = folder, [size]} | rest], remaining, acc)
       when not is_nil(crc) do
    assign_substreams(rest, remaining, [
      Map.put(folder, :substreams, [%{size: size, crc32: crc}]) | acc
    ])
  end

  defp assign_substreams([{folder, sizes} | rest], crc, acc) do
    {digests, remaining} = Enum.split(crc, length(sizes))

    if length(digests) == length(sizes) do
      streams = Enum.zip_with(sizes, digests, &%{size: &1, crc32: &2})
      assign_substreams(rest, remaining, [Map.put(folder, :substreams, streams) | acc])
    else
      :error
    end
  end

  defp bind_packs([], [], _, acc), do: {:ok, Enum.reverse(acc)}
  defp bind_packs([], _, _, _), do: :error

  defp bind_packs([folder | rest], packed, index, acc) do
    {streams, remaining} = Enum.split(packed, length(folder.packed_indices))

    if length(streams) == length(folder.packed_indices) do
      folder =
        Map.merge(folder, %{
          index: index,
          packed_streams: streams,
          compressed_size: Enum.sum(Enum.map(streams, & &1.size))
        })

      bind_packs(rest, remaining, index + 1, [folder | acc])
    else
      :error
    end
  end
end
