defmodule FormatParser.Data.ArrowIPC do
  @moduledoc "Bounded Apache Arrow IPC file/stream inventory, shared by Arrow and Feather V2."
  alias FormatParser.Data
  alias FormatParser.Data.{ArrowFooter, ArrowMessage}
  @max_messages 4096
  @max_metadata 16 * 1024 * 1024
  @max_descriptors 65_536

  @doc "Reads an Arrow IPC file; signature recognition is preserved on malformed inputs."
  @spec parse(binary()) :: Data.t()
  def parse(file) do
    base = base(file, :file)

    metadata =
      case ArrowFooter.parse(file) do
        {:ok, footer} -> file_inventory(file, footer)
        {:error, issue} -> %{warnings: [issue]}
      end

    %Data{format: :arrow, intrinsics: Map.merge(base, metadata)}
  end

  @doc "Recognizes a stream only after a fully validated schema message with zero body length."
  @spec stream_or_unknown(binary()) :: Data.t() | {:error, binary()}
  def stream_or_unknown(file) do
    case ArrowMessage.parse(file, 0, byte_size(file), @max_descriptors) do
      {:ok, %{type: :schema, body_length: 0, details: %{schema: _}} = first, used} ->
        state = append(initial(0), first, used)
        state = walk(file, byte_size(file), state)
        %Data{format: :arrow, intrinsics: Map.merge(base(file, :stream), finish(state, nil))}

      _ ->
        {:error, file}
    end
  end

  defp base(file, kind),
    do: %{
      encoding: kind,
      file_size: byte_size(file),
      complete: false,
      body_payloads_read: false,
      data_extracted: false
    }

  defp file_inventory(file, footer) do
    state = walk(file, footer.offset, initial(8))
    Map.put(finish(state, footer), :footer, footer)
  end

  defp initial(offset),
    do: %{
      offset: offset,
      messages: [],
      count: 0,
      metadata_bytes: 0,
      descriptor_count: 0,
      warnings: [],
      eos: nil,
      reached_end: false
    }

  defp walk(_, limit, %{offset: offset} = state) when offset == limit,
    do: %{state | reached_end: true}

  defp walk(_, _, %{count: count} = state) when count >= @max_messages,
    do: warn(state, :arrow_message_limit)

  defp walk(_, _, %{metadata_bytes: total} = state) when total >= @max_metadata,
    do: warn(state, :arrow_metadata_budget)

  defp walk(file, limit, state) do
    case ArrowMessage.parse(file, state.offset, limit, @max_descriptors - state.descriptor_count) do
      {:ok, message, used} ->
        if state.metadata_bytes + message.metadata_length <= @max_metadata do
          walk(file, limit, append(state, message, used))
        else
          warn(state, :arrow_metadata_budget)
        end

      {:eos, finish} ->
        state = %{
          state
          | offset: finish,
            eos: %{offset: state.offset, length: finish - state.offset},
            reached_end: finish == limit
        }

        if finish == limit, do: state, else: warn(state, :arrow_unexpected_bytes_after_eos)

      {:error, issue} ->
        warn(state, issue)
    end
  end

  defp append(state, message, used) do
    state = %{
      state
      | offset: message.end_offset,
        messages: [message | state.messages],
        count: state.count + 1,
        metadata_bytes: state.metadata_bytes + message.metadata_length,
        descriptor_count: state.descriptor_count + used
    }

    if message.details.complete,
      do: state,
      else: warn(state, Map.get(message.details, :warning, :arrow_incomplete_message))
  end

  defp finish(state, footer) do
    messages = Enum.reverse(state.messages)
    {schema, schema_warnings} = schema(messages, footer)

    warnings =
      Enum.reverse(state.warnings) ++
        schema_warnings ++ footer_warnings(messages, footer) ++ batch_warnings(messages, schema)

    %{
      schema: schema,
      messages: messages,
      statistics: stats(messages),
      eos: state.eos,
      complete: state.reached_end and warnings == [],
      warnings: Enum.uniq(warnings),
      parsed_until: state.offset,
      metadata_bytes: state.metadata_bytes
    }
  end

  defp schema(
         [%{type: :schema, details: %{schema: schema}, version_code: version} | rest],
         footer
       ) do
    warnings =
      if Enum.any?(rest, &(&1.type == :schema)), do: [:arrow_multiple_schema_messages], else: []

    warnings =
      warnings
      |> note(is_map(footer) and schema != footer.schema, :arrow_footer_schema_mismatch)
      |> note(is_map(footer) and version != footer.version_code, :arrow_footer_version_mismatch)
      |> note(Enum.any?(rest, &(&1.version_code != version)), :arrow_message_version_mismatch)
      |> note(schema.endianness not in [:little, :big], :arrow_unsupported_endianness)
      |> note(
        is_nil(schema.expected_buffers) or Enum.any?(schema.features, &is_tuple/1),
        :arrow_unsupported_schema_layout
      )

    {schema, warnings}
  end

  defp schema(_, footer),
    do: {if(is_map(footer), do: footer.schema), [:arrow_missing_initial_schema]}

  defp footer_warnings(_, nil), do: []

  defp footer_warnings(messages, footer) do
    actual =
      messages
      |> Enum.filter(&(&1.type in [:dictionary_batch, :record_batch]))
      |> Enum.map(&message_block/1)

    declared = Enum.sort_by(footer.dictionary_blocks ++ footer.record_blocks, & &1.offset)
    if actual == declared, do: [], else: [:arrow_footer_block_mismatch]
  end

  defp message_block(message),
    do: %{
      type: message.type,
      offset: message.offset,
      metadata_length: message.framed_metadata_length,
      body_length: message.body_length,
      end_offset: message.end_offset
    }

  defp batch_warnings(_, nil), do: []
  defp batch_warnings(messages, schema), do: Enum.flat_map(messages, &validate_batch(&1, schema))

  defp validate_batch(
         %{
           type: :record_batch,
           version: :v5,
           details: %{
             field_node_count: nodes,
             buffer_count: buffers,
             variadic_buffer_counts: variadic,
             field_nodes: field_nodes,
             row_count: rows
           }
         },
         schema
       ) do
    []
    |> note(
      is_integer(schema.expected_field_nodes) and nodes != schema.expected_field_nodes,
      :arrow_field_node_count_mismatch
    )
    |> note(
      is_integer(schema.expected_buffers) and
        buffers != schema.expected_buffers + Enum.sum(variadic),
      :arrow_buffer_count_mismatch
    )
    |> note(
      is_integer(schema.variadic_field_count) and length(variadic) != schema.variadic_field_count,
      :arrow_variadic_count_mismatch
    )
    |> note(
      not root_lengths_match?(schema.fields, field_nodes, rows),
      :arrow_root_field_length_mismatch
    )
  end

  defp validate_batch(
         %{type: :dictionary_batch, version: version, details: %{dictionary_id: id} = details},
         schema
       ) do
    case Enum.find(schema.dictionaries, &(&1.id == id)) do
      nil -> [:arrow_unknown_dictionary_id]
      %{value_layout: layout} when version == :v5 -> validate_dictionary(layout, details)
      _ -> []
    end
  end

  defp validate_batch(_, _), do: []

  defp validate_dictionary(layout, details) do
    []
    |> note(
      is_integer(layout.nodes) and details.field_node_count != layout.nodes,
      :arrow_dictionary_node_count_mismatch
    )
    |> note(
      is_integer(layout.buffers) and
        details.buffer_count != layout.buffers + Enum.sum(details.variadic_buffer_counts),
      :arrow_dictionary_buffer_count_mismatch
    )
    |> note(
      is_integer(layout.variadic) and length(details.variadic_buffer_counts) != layout.variadic,
      :arrow_dictionary_variadic_count_mismatch
    )
    |> note(
      not match?([%{length: length} | _] when length == details.row_count, details.field_nodes),
      :arrow_dictionary_root_length_mismatch
    )
  end

  defp root_lengths_match?(fields, nodes, rows) do
    indexed = Enum.with_index(nodes) |> Map.new(fn {n, i} -> {i, n.length} end)

    {valid, _} =
      Enum.reduce(fields, {true, 0}, fn field, {valid, index} ->
        {valid and Map.get(indexed, index) == rows, index + physical_nodes(field)}
      end)

    valid
  end

  defp physical_nodes(%{dictionary: dictionary}) when is_map(dictionary), do: 1
  defp physical_nodes(field), do: 1 + Enum.sum(Enum.map(field.children, &physical_nodes/1))

  defp note(warnings, true, issue), do: [issue | warnings]
  defp note(warnings, _, _), do: warnings

  defp stats(messages) do
    records = Enum.filter(messages, &(&1.type == :record_batch))
    dictionaries = Enum.filter(messages, &(&1.type == :dictionary_batch))

    %{
      message_count: length(messages),
      record_batch_count: length(records),
      dictionary_batch_count: length(dictionaries),
      row_count: sum(records, :row_count),
      dictionary_value_count: sum(dictionaries, :row_count),
      field_node_count: sum(records ++ dictionaries, :field_node_count),
      buffer_count: sum(records ++ dictionaries, :buffer_count),
      body_bytes: Enum.sum(Enum.map(messages, & &1.body_length)),
      compression_codecs:
        messages |> Enum.map(&codec/1) |> Enum.reject(&is_nil/1) |> Enum.frequencies()
    }
  end

  defp sum(messages, field) do
    values = Enum.map(messages, &Map.get(&1.details, field))
    if Enum.all?(values, &is_integer/1), do: Enum.sum(values), else: nil
  end

  defp codec(%{details: %{compression: %{codec: codec}}}), do: codec
  defp codec(_), do: nil
  defp warn(state, issue), do: %{state | warnings: [issue | state.warnings]}
end
