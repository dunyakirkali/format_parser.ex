defmodule FormatParser.Data.SQLitePage do
  @moduledoc "SQLite b-tree page headers and bounded cell pointer inventories."
  alias FormatParser.Data.SQLiteHeader
  @types %{2 => :index_interior, 5 => :table_interior, 10 => :index_leaf, 13 => :table_leaf}

  @doc "Reads a b-tree header at page one offset 100, otherwise offset zero."
  @spec parse(binary(), map(), pos_integer()) :: {:ok, map(), binary()} | {:error, atom()}
  def parse(file, header, page), do: read(file, header, page, :schema)

  @doc "Reads only an object root page header, never its cell pointers or payloads."
  @spec header_only(binary(), map(), pos_integer()) :: {:ok, map(), binary()} | {:error, atom()}
  def header_only(file, header, page), do: read(file, header, page, :header_only)

  defp read(file, header, page, mode) do
    offset = if page == 1, do: 100, else: 0

    case SQLiteHeader.page(file, header, page) do
      bytes when is_binary(bytes) -> page_header(bytes, page, offset, mode)
      _ -> {:error, :sqlite_invalid_page_number}
    end
  end

  defp page_header(bytes, page, offset, mode) do
    case binary_part(bytes, offset, byte_size(bytes) - offset) do
      <<kind, free::16, cells::16, content::16, fragments, rest::binary>>
      when is_map_key(@types, kind) ->
        interior = kind in [2, 5]
        start = if content == 0, do: 65_536, else: content

        header = %{
          page: page,
          type: Map.fetch!(@types, kind),
          interior: interior,
          header_offset: offset,
          first_freeblock: free,
          cell_count: cells,
          cell_content_start: start,
          fragmented_free_bytes: fragments,
          header_size: if(interior, do: 12, else: 8)
        }

        page_details(bytes, rest, header, mode)

      _ ->
        {:error, :sqlite_invalid_btree_header}
    end
  end

  defp page_details(bytes, tail, header, :header_only) do
    with {:ok, right, _} <- right_child(tail, header.interior),
         true <- valid_header?(header, byte_size(bytes)) do
      {:ok, Map.put(header, :right_child, right), bytes}
    else
      _ -> {:error, :sqlite_invalid_btree_header}
    end
  end

  defp page_details(_, _, %{cell_count: count}, :schema) when count > 8192,
    do: {:error, :sqlite_schema_cell_limit}

  defp page_details(bytes, tail, header, :schema) do
    with {:ok, right, ptrs} <- right_child(tail, header.interior),
         true <- header.cell_count * 2 <= byte_size(ptrs),
         true <- valid_header?(header, byte_size(bytes)),
         <<array::binary-size(header.cell_count * 2), _::binary>> <- ptrs,
         offsets <- for(<<offset::16 <- array>>, do: offset),
         true <- valid_offsets?(offsets, header.cell_content_start, byte_size(bytes)) do
      {:ok, Map.merge(header, %{right_child: right, cell_offsets: offsets}), bytes}
    else
      _ -> {:error, :sqlite_invalid_cell_pointer_array}
    end
  end

  defp right_child(<<right::32, tail::binary>>, true), do: {:ok, right, tail}
  defp right_child(tail, false), do: {:ok, nil, tail}
  defp right_child(_, _), do: :error

  defp valid_header?(h, usable) do
    pointer_end = h.header_offset + h.header_size + h.cell_count * 2

    pointer_end <= h.cell_content_start and h.cell_content_start <= usable and
      h.fragmented_free_bytes <= 60 and
      (h.first_freeblock == 0 or
         (h.first_freeblock >= h.cell_content_start and h.first_freeblock + 4 <= usable))
  end

  defp valid_offsets?(offsets, start, usable),
    do:
      Enum.all?(offsets, &(&1 >= start and &1 < usable)) and
        MapSet.size(MapSet.new(offsets)) == length(offsets)

  @doc "Validates freeblock chain and returns declared lengths without reading free content."
  @spec freeblocks(binary(), map()) :: {:ok, list()} | {:error, atom()}
  def freeblocks(bytes, page),
    do: freeblocks(bytes, page.first_freeblock, page.cell_content_start, 0, [])

  defp freeblocks(_, 0, _, _, acc), do: {:ok, Enum.reverse(acc)}
  defp freeblocks(_, _, _, count, _) when count >= 1024, do: {:error, :sqlite_freeblock_limit}

  defp freeblocks(bytes, offset, lower, count, acc)
       when offset >= lower and offset + 4 <= byte_size(bytes) do
    <<next::16, size::16>> = binary_part(bytes, offset, 4)

    if size >= 4 and offset + size <= byte_size(bytes) and (next == 0 or next >= offset + size) do
      freeblocks(bytes, next, offset + size, count + 1, [%{offset: offset, length: size} | acc])
    else
      {:error, :sqlite_invalid_freeblock}
    end
  end

  defp freeblocks(_, _, _, _, _), do: {:error, :sqlite_invalid_freeblock}
end
