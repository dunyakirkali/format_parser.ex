defmodule FormatParser.Data.ArrowBatch do
  @moduledoc "Arrow IPC record/dictionary batch metadata: field nodes and inert buffer ranges."
  alias FormatParser.Data.FlatBuffer, as: FB
  @max_descriptors 65_536

  @doc "Reads batch metadata only, rejecting negative sizes, out-of-body offsets and exhausted budgets."
  @spec parse(map(), non_neg_integer(), non_neg_integer()) ::
          {:ok, map(), non_neg_integer()} | {:error, atom()}
  def parse(table, body_length, budget) do
    with {:ok, length} when is_integer(length) and length >= 0 <- FB.scalar(table, 0, :i64, 0),
         {:ok, nodes} <- FB.vector(table, 1, 16),
         {:ok, buffers} <- FB.vector(table, 2, 16),
         {:ok, variadic} <- FB.vector(table, 4, 8),
         count = count(nodes) + count(buffers) + count(variadic),
         true <- count <= min(budget, @max_descriptors),
         {:ok, node_list} <- collect(nodes, &node/2),
         {:ok, buffer_list} <- collect(buffers, &buffer(&1, &2, body_length)),
         {:ok, counts} <- collect(variadic, &variadic_count/2),
         {:ok, compression} <- compression(table) do
      result = %{
        row_count: length,
        field_nodes: node_list,
        field_node_count: Kernel.length(node_list),
        buffers: buffer_list,
        buffer_count: Kernel.length(buffer_list),
        variadic_buffer_counts: counts,
        compression: compression,
        buffers_valid: disjoint?(buffer_list)
      }

      {:ok, result, count}
    else
      false -> {:error, :arrow_batch_descriptor_limit}
      {:error, issue} -> {:error, issue}
      _ -> {:error, :arrow_invalid_batch_length}
    end
  end

  defp count(nil), do: 0
  defp count(vector), do: vector.count

  @doc "Collects a bounded FlatBuffers vector with an element decoder."
  @spec collect(map() | nil, (map(), non_neg_integer() -> {:ok, term()} | {:error, atom()})) ::
          {:ok, list()} | {:error, atom()}
  def collect(nil, _), do: {:ok, []}
  def collect(%{count: 0}, _), do: {:ok, []}

  def collect(vector, fun) do
    result =
      Enum.reduce_while(0..(vector.count - 1), {:ok, []}, fn index, {:ok, acc} ->
        case fun.(vector, index) do
          {:ok, item} -> {:cont, {:ok, [item | acc]}}
          {:error, issue} -> {:halt, {:error, issue}}
        end
      end)

    case result do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      error -> error
    end
  end

  defp node(vector, index) do
    case FB.element_struct(vector, index) do
      {:ok, <<length::little-signed-64, nulls::little-signed-64>>}
      when length >= 0 and nulls >= -1 and nulls <= length ->
        {:ok, %{length: length, null_count: if(nulls == -1, do: nil, else: nulls)}}

      {:error, issue} ->
        {:error, issue}

      _ ->
        {:error, :arrow_invalid_field_node}
    end
  end

  defp buffer(vector, index, body_length) do
    case FB.element_struct(vector, index) do
      {:ok, <<offset::little-signed-64, length::little-signed-64>>}
      when offset >= 0 and length >= 0 and offset + length <= body_length ->
        {:ok,
         %{
           offset: offset,
           length: length,
           end_offset: offset + length,
           in_bounds: true,
           aligned: rem(offset, 8) == 0
         }}

      {:error, issue} ->
        {:error, issue}

      _ ->
        {:error, :arrow_buffer_out_of_bounds}
    end
  end

  defp variadic_count(vector, index) do
    case FB.element_scalar(vector, index, :i64) do
      {:ok, count} when count >= 0 -> {:ok, count}
      {:error, issue} -> {:error, issue}
      _ -> {:error, :arrow_invalid_variadic_count}
    end
  end

  defp compression(root) do
    with {:ok, table} <- FB.table(root, 3) do
      case table do
        nil -> {:ok, nil}
        _ -> compression_fields(table)
      end
    end
  end

  defp compression_fields(table) do
    with {:ok, codec} <- FB.scalar(table, 0, :i8, 0),
         {:ok, method} <- FB.scalar(table, 1, :i8, 0) do
      {:ok,
       %{
         codec: Map.get(%{0 => :lz4_frame, 1 => :zstd}, codec, {:unknown, codec}),
         method: if(method == 0, do: :buffer, else: {:unknown, method})
       }}
    end
  end

  defp disjoint?(buffers) do
    Enum.all?(buffers, & &1.aligned) and
      buffers
      |> Enum.reject(&(&1.length == 0))
      |> Enum.sort_by(& &1.offset)
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.all?(fn [a, b] -> a.end_offset <= b.offset end)
  end
end
