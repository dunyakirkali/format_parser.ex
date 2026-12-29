defmodule FormatParser.Data.ArrowFooter do
  @moduledoc "Arrow IPC file footer and ordered dictionary/record block descriptors."
  alias FormatParser.Data.{ArrowBatch, ArrowMessage, ArrowSchema, FlatBuffer}
  @max_footer 8 * 1024 * 1024
  @max_blocks 4096

  @doc "Read validated footer FlatBuffer without touching any body or buffer payload."
  @spec parse(binary()) :: {:ok, map()} | {:error, atom()}
  def parse(bytes) when byte_size(bytes) >= 18 do
    finish = byte_size(bytes) - 10

    case binary_part(bytes, finish, 10) do
      <<size::little-signed-32, "ARROW1">>
      when size > 0 and size <= @max_footer and size <= finish - 8 ->
        offset = finish - size
        decode(binary_part(bytes, offset, size), offset, size)

      <<size::little-signed-32, "ARROW1">> when size > @max_footer ->
        {:error, :arrow_footer_limit}

      <<_::32, "ARROW1">> ->
        {:error, :arrow_invalid_footer_length}

      _ ->
        {:error, :arrow_footer_magic_mismatch}
    end
  end

  def parse(_), do: {:error, :arrow_truncated_file}

  defp decode(bytes, offset, size) do
    with {:ok, root} <- FlatBuffer.root(bytes),
         {:ok, version} <- FlatBuffer.scalar(root, 0, :i16, 0),
         {:ok, schema_table} when is_map(schema_table) <- FlatBuffer.table(root, 1),
         {:ok, schema} <- ArrowSchema.parse(schema_table),
         {:ok, dictionaries} <- blocks(root, 2, :dictionary_batch, offset),
         {:ok, records} <- blocks(root, 3, :record_batch, offset),
         true <- length(dictionaries) + length(records) <= @max_blocks,
         {:ok, metadata} <- ArrowSchema.key_values(root, 4) do
      {:ok,
       %{
         offset: offset,
         length: size,
         version: ArrowMessage.version(version),
         version_code: version,
         schema: schema,
         dictionary_blocks: dictionaries,
         record_blocks: records,
         custom_metadata: metadata
       }}
    else
      false -> {:error, :arrow_footer_block_limit}
      {:error, issue} -> {:error, issue}
      _ -> {:error, :arrow_missing_footer_schema}
    end
  end

  defp blocks(root, field, kind, footer_offset) do
    with {:ok, vector} <- FlatBuffer.vector(root, field, 24),
         true <- is_nil(vector) or vector.count <= @max_blocks do
      ArrowBatch.collect(vector, &block(&1, &2, kind, footer_offset))
    else
      false -> {:error, :arrow_footer_block_limit}
      error -> error
    end
  end

  defp block(vector, index, kind, footer) do
    case FlatBuffer.element_struct(vector, index) do
      {:ok,
       <<offset::little-signed-64, metadata::little-signed-32, _padding::32,
         body::little-signed-64>>}
      when offset >= 8 and metadata > 0 and body >= 0 and offset + metadata + body <= footer ->
        {:ok,
         %{
           type: kind,
           offset: offset,
           metadata_length: metadata,
           body_length: body,
           end_offset: offset + metadata + body
         }}

      {:error, issue} ->
        {:error, issue}

      _ ->
        {:error, :arrow_footer_block_out_of_bounds}
    end
  end
end
