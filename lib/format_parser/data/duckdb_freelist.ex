defmodule FormatParser.Data.DuckDBFreelist do
  @moduledoc "DuckDB checkpoint free-list, shared block and metadata allocation descriptors."
  import Bitwise
  alias FormatParser.Data.DuckDBChain
  @invalid 0xFFFFFFFFFFFFFFFF
  @max_entries 16_384
  @max_metadata 4096

  @doc "Reads only checkpoint allocation metadata, never reads free or shared data blocks."
  @spec parse(binary(), map()) :: {map(), map() | nil}
  def parse(_, %{free_list: @invalid}),
    do:
      {%{
         present: false,
         complete: true,
         warnings: [],
         free_count: 0,
         shared_count: 0,
         metadata_block_count: 0
       }, nil}

  def parse(file, header) do
    case DuckDBChain.read(file, header, header.free_list) do
      {:ok, bytes, chain} ->
        decode(bytes, header.block_count, header.physical_block_count, chain)

      {:error, issue, chain} ->
        {%{present: true, complete: false, warnings: [issue], chain: chain}, nil}
    end
  end

  defp decode(bytes, count, physical, chain) do
    with {:ok, free, rest} <- entries(bytes, count, 8, @max_entries, :free),
         {:ok, shared, rest} <- entries(rest, min(count, physical), 12, @max_entries, :shared),
         {:ok, metadata, _} <- entries(rest, min(count, physical), 16, @max_metadata, :metadata),
         true <- disjoint?(free, shared, metadata),
         true <- chain_allocated?(chain, metadata) do
      descriptors =
        Enum.map(metadata, fn {id, bits} ->
          %{
            block_id: id,
            free_slot_bitmap: bits,
            free_slots: free_slots(bits),
            free_slot_count: length(free_slots(bits))
          }
        end)

      {%{
         present: true,
         complete: true,
         warnings: [],
         chain: chain,
         free_blocks: free,
         free_count: length(free),
         physical_free_count: Enum.count(free, &(&1 < physical)),
         absent_free_count: Enum.count(free, &(&1 >= physical)),
         shared_blocks:
           Enum.map(shared, fn {id, references} -> %{block_id: id, references: references} end),
         shared_count: length(shared),
         metadata_blocks: descriptors,
         metadata_block_count: length(metadata)
       }, Map.new(metadata)}
    else
      {:error, issue} ->
        {%{present: true, complete: false, warnings: [issue], chain: chain}, nil}

      false ->
        {%{
           present: true,
           complete: false,
           warnings: [:duckdb_conflicting_allocation_metadata],
           chain: chain
         }, nil}
    end
  end

  defp entries(<<n::little-64, rest::binary>>, count, width, max, type)
       when n <= max and n * width <= byte_size(rest) do
    <<data::binary-size(n * width), tail::binary>> = rest
    values = parse_entries(data, type)
    ids = if type == :free, do: values, else: Enum.map(values, &elem(&1, 0))

    if Enum.all?(ids, &(&1 < count)) and MapSet.size(MapSet.new(ids)) == length(ids),
      do: {:ok, values, tail},
      else: {:error, :duckdb_invalid_allocation_entries}
  end

  defp entries(_, _, _, _, _), do: {:error, :duckdb_allocation_limit_or_truncated}
  defp parse_entries(bytes, :free), do: for(<<id::little-64 <- bytes>>, do: id)

  defp parse_entries(bytes, :shared),
    do: for(<<id::little-64, count::little-32 <- bytes>>, do: {id, count})

  defp parse_entries(bytes, :metadata),
    do: for(<<id::little-64, bitmap::little-64 <- bytes>>, do: {id, bitmap})

  defp free_slots(bitmap), do: for(slot <- 0..63, (bitmap &&& 1 <<< slot) != 0, do: slot)

  defp disjoint?(free, shared, metadata) do
    a = MapSet.new(free)
    b = MapSet.new(shared, &elem(&1, 0))
    c = MapSet.new(metadata, &elem(&1, 0))

    MapSet.disjoint?(a, b) and MapSet.disjoint?(a, c) and MapSet.disjoint?(b, c) and
      Enum.all?(shared, &(elem(&1, 1) >= 2))
  end

  defp chain_allocated?(chain, metadata) do
    allocation = Map.new(metadata)

    Enum.all?(chain.subblocks, fn ref ->
      case Map.fetch(allocation, ref.block_id) do
        {:ok, bitmap} -> (bitmap &&& 1 <<< ref.slot) == 0
        :error -> false
      end
    end)
  end
end
