defmodule FormatParser.Data.ArrowMessage do
  @moduledoc "Encapsulated Arrow IPC message framing and metadata, not record bodies."
  alias FormatParser.Data.{ArrowBatch, ArrowSchema, FlatBuffer}
  @max_metadata 8 * 1024 * 1024

  @doc "Parses one modern or legacy framed IPC message within a supplied end offset."
  @spec parse(binary(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {:ok, map(), non_neg_integer()} | {:eos, non_neg_integer()} | {:error, atom()}
  def parse(file, offset, limit, budget) do
    with {:ok, width, size} <- prefix(file, offset, limit),
         true <- size <= @max_metadata and offset + width + size <= limit do
      if size == 0,
        do: {:eos, offset + width},
        else: message(file, offset, width, size, limit, budget)
    else
      false -> {:error, :arrow_message_metadata_limit_or_truncated}
      {:error, issue} -> {:error, issue}
    end
  end

  defp prefix(file, offset, limit) when offset + 4 <= limit and limit <= byte_size(file) do
    case binary_part(file, offset, 4) do
      <<0xFFFFFFFF::little-32>> when offset + 8 <= limit ->
        <<size::little-signed-32>> = binary_part(file, offset + 4, 4)
        if size >= 0, do: {:ok, 8, size}, else: {:error, :arrow_invalid_metadata_length}

      <<size::little-signed-32>> when size >= 0 ->
        {:ok, 4, size}

      _ ->
        {:error, :arrow_invalid_message_prefix}
    end
  end

  defp prefix(_, _, _), do: {:error, :arrow_truncated_message_prefix}

  defp message(file, offset, width, size, limit, budget) do
    meta_offset = offset + width
    body_offset = meta_offset + size

    with {:ok, root} <- FlatBuffer.root(binary_part(file, meta_offset, size)),
         {:ok, version} <- FlatBuffer.scalar(root, 0, :i16, 0),
         {:ok, type} <- FlatBuffer.scalar(root, 1, :u8, 0),
         {:ok, header} <- FlatBuffer.table(root, 2),
         {:ok, body} when is_integer(body) and body >= 0 <- FlatBuffer.scalar(root, 3, :i64, 0),
         true <- body_offset + body <= limit and rem(body_offset, 8) == 0 and rem(body, 8) == 0,
         {:ok, kv} <- ArrowSchema.key_values(root, 4),
         {:ok, details, used} <- details(type, header, body, budget, version),
         total = used + length(kv),
         :ok <- descriptor_budget(total, budget) do
      info = %{
        offset: offset,
        framing: if(width == 8, do: :continuation, else: :legacy),
        prefix_bytes: width,
        metadata_offset: meta_offset,
        metadata_length: size,
        framed_metadata_length: width + size,
        body_offset: body_offset,
        body_length: body,
        end_offset: body_offset + body,
        version: version(version),
        version_code: version,
        type: kind(type),
        custom_metadata: kv,
        details: details
      }

      {:ok, info, total}
    else
      false -> {:error, :arrow_message_body_out_of_bounds_or_unaligned}
      {:error, issue} -> {:error, issue}
      _ -> {:error, :arrow_invalid_message_body_length}
    end
  end

  defp descriptor_budget(total, budget) when total <= budget, do: :ok
  defp descriptor_budget(_, _), do: {:error, :arrow_message_descriptor_limit}

  defp schema_descriptor_count(schema),
    do: schema.total_fields + length(schema.custom_metadata) + field_metadata_count(schema.fields)

  defp field_metadata_count(fields),
    do:
      Enum.sum(
        Enum.map(fields, &(length(&1.custom_metadata) + field_metadata_count(&1.children)))
      )

  defp details(_, _, _, _, version) when version not in [3, 4],
    do: {:ok, %{complete: false, warning: :arrow_unsupported_metadata_version}, 0}

  defp details(1, header, 0, _, _) when is_map(header) do
    case ArrowSchema.parse(header) do
      {:ok, schema} -> {:ok, %{schema: schema, complete: true}, schema_descriptor_count(schema)}
      error -> error
    end
  end

  defp details(1, _, _, _, _), do: {:error, :arrow_invalid_schema_message}
  defp details(3, header, body, budget, _) when is_map(header), do: batch(header, body, budget)

  defp details(2, header, body, budget, _) when is_map(header) do
    with {:ok, id} <- FlatBuffer.scalar(header, 0, :i64, 0),
         {:ok, batch_table} when is_map(batch_table) <- FlatBuffer.table(header, 1),
         {:ok, delta} <- FlatBuffer.scalar(header, 2, :bool, false),
         {:ok, result, used} <- batch(batch_table, body, budget) do
      {:ok, Map.merge(result, %{dictionary_id: id, is_delta: delta}), used}
    else
      {:error, issue} -> {:error, issue}
      _ -> {:error, :arrow_invalid_dictionary_batch}
    end
  end

  defp details(type, nil, _, _, _) when type in [2, 3], do: {:error, :arrow_missing_batch_header}

  defp details(_, _, _, _, _),
    do: {:ok, %{complete: false, warning: :arrow_unsupported_message_type}, 0}

  defp batch(header, body, budget) do
    with {:ok, result, used} <- ArrowBatch.parse(header, body, budget) do
      warning = if result.buffers_valid, do: nil, else: :arrow_invalid_buffer_layout

      warning =
        if supported_compression?(result.compression),
          do: warning,
          else: :arrow_unsupported_compression

      {:ok, Map.merge(result, %{complete: is_nil(warning), warning: warning}), used}
    end
  end

  defp supported_compression?(nil), do: true

  defp supported_compression?(%{codec: codec, method: :buffer}) when codec in [:lz4_frame, :zstd],
    do: true

  defp supported_compression?(_), do: false

  @doc "Converts numeric metadata version without claiming support for newer versions."
  @spec version(integer()) :: atom() | tuple()
  def version(code),
    do: Map.get(%{0 => :v1, 1 => :v2, 2 => :v3, 3 => :v4, 4 => :v5}, code, {:unknown, code})

  defp kind(code),
    do:
      Map.get(
        %{
          0 => :none,
          1 => :schema,
          2 => :dictionary_batch,
          3 => :record_batch,
          4 => :tensor,
          5 => :sparse_tensor
        },
        code,
        {:unknown, code}
      )
end
