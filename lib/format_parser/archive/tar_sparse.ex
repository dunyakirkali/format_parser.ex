defmodule FormatParser.Archive.TarSparse do
  @moduledoc "Bounded old GNU sparse headers and extension map descriptors."
  alias FormatParser.Archive.{TarFields, TarPax, ZIPFields}
  @max_extents 4096
  @max_extensions 256

  @doc "Reads an old GNU sparse map and determines the exact stored data offset."
  @spec parse(binary(), binary(), map(), non_neg_integer()) ::
          {:ok, map(), non_neg_integer(), non_neg_integer()} | {:error, atom()}
  def parse(file, header, entry, remaining_headers) do
    with <<_::binary-size(386), map::binary-size(96), extended, real::binary-size(12), _::binary>> <-
           header,
         {:ok, logical, _} when logical >= 0 <- TarFields.number(real),
         {:ok, extents} <- pairs(map, []),
         {:ok, more} <- continuation(extended),
         {:ok, extents, offset, count} <-
           extensions(
             file,
             entry.header_offset + 512,
             extents,
             more,
             0,
             min(remaining_headers, @max_extensions)
           ),
         {:ok, validated} <- TarPax.validate_extents(Enum.reverse(extents), logical, entry.size) do
      {:ok, Map.merge(validated, %{version: :old_gnu, map_bytes: 0, extension_blocks: count}),
       offset, count}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_gnu_sparse_map}
    end
  end

  defp pairs(<<>>, acc), do: {:ok, acc}

  defp pairs(<<pair::binary-size(24), rest::binary>>, acc) do
    with {:ok, extent} <- TarFields.sparse_pair(pair) do
      pairs(rest, if(extent, do: [extent | acc], else: acc))
    end
  end

  defp pairs(_, _), do: :error

  defp continuation(value) when value in [0, ?0], do: {:ok, false}
  defp continuation(value) when value in [1, ?1], do: {:ok, true}
  defp continuation(_), do: :error

  defp extensions(_, offset, extents, false, count, _), do: {:ok, extents, offset, count}

  defp extensions(_, _, _, true, count, limit) when count >= limit,
    do: {:error, :tar_sparse_extension_limit}

  defp extensions(file, offset, extents, true, count, limit) do
    with <<map::binary-size(504), extended, _::binary-size(7)>> <-
           ZIPFields.slice(file, offset, 512),
         {:ok, extents} when length(extents) <= @max_extents <- pairs(map, extents),
         {:ok, more} <- continuation(extended) do
      extensions(file, offset + 512, extents, more, count + 1, limit)
    else
      _ -> {:error, :invalid_or_truncated_gnu_sparse_extension}
    end
  end
end
