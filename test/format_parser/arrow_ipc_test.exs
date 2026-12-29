defmodule FormatParser.ArrowIPCTest do
  use ExUnit.Case, async: true
  alias FormatParser.Data
  alias FormatParser.Data.FlatBuffer

  defp parse(bytes) do
    assert %Data{format: :arrow, intrinsics: result} = FormatParser.parse(bytes)
    result
  end

  defp fixture(name), do: File.read!("priv/test-arrow-#{name}.arrow")

  defp patch(bytes, offset, replacement) do
    size = byte_size(replacement)

    binary_part(bytes, 0, offset) <>
      replacement <> binary_part(bytes, offset + size, byte_size(bytes) - offset - size)
  end

  defp footer_table(bytes, footer) do
    {:ok, root} = FlatBuffer.root(binary_part(bytes, footer.offset, footer.length))
    root
  end

  test "nested compressed Arrow file agrees with independent PyArrow schema and batch counts" do
    result = parse(fixture("nested"))
    assert result.complete
    assert result.encoding == :file
    assert result.schema.field_count == 8
    assert result.schema.total_fields == 14
    assert result.schema.expected_field_nodes == 14
    assert result.schema.expected_buffers == 28

    assert Enum.map(result.schema.fields, & &1.name) == [
             "id",
             "label",
             "nested",
             "price",
             "time",
             "binary",
             "tags",
             "large"
           ]

    assert result.statistics.record_batch_count == 3
    assert result.statistics.dictionary_batch_count == 1
    assert result.statistics.row_count == 7
    assert result.statistics.dictionary_value_count == 3
    assert result.statistics.field_node_count == 43
    assert result.statistics.buffer_count == 87
    assert result.statistics.compression_codecs == %{zstd: 4}
    assert result.footer.schema == result.schema
    assert result.footer.version == :v5
    assert [%{key: "footer-only", value_bytes: 12}] = result.footer.custom_metadata
    assert [_, dictionary | records] = result.messages
    assert dictionary.details.dictionary_id == 0
    assert dictionary.details.row_count == 3
    assert Enum.map(records, & &1.details.row_count) == [3, 3, 1]
    assert Enum.all?(records, &(&1.details.buffers_valid and &1.details.field_node_count == 14))
    assert Enum.any?(hd(records).details.field_nodes, &(&1.null_count == 1))
    assert [%{key: "batch-note", value_bytes: 12}] = hd(records).custom_metadata
    refute inspect(result) =~ "not returned by parser"
    refute inspect(result) =~ "synthetic data value"
    refute result.body_payloads_read
    refute result.data_extracted
  end

  test "valid stream recognition, LZ4 metadata, EOS and stream closure" do
    bytes = fixture("stream")
    result = parse(bytes)
    assert result.complete
    assert result.encoding == :stream
    assert result.statistics.row_count == 7
    assert result.statistics.compression_codecs == %{lz4_frame: 4}
    assert result.eos.length == 8
    closed = parse(binary_part(bytes, 0, byte_size(bytes) - 8))
    assert closed.complete
    assert closed.eos == nil
    assert closed.statistics.row_count == 7
    extra = parse(bytes <> <<0>>)
    refute extra.complete
    assert :arrow_unexpected_bytes_after_eos in extra.warnings
  end

  test "Feather V2 wire format stays Arrow; no guessed distinction" do
    result = parse(fixture("feather2"))
    assert result.complete
    assert result.encoding == :file
    assert result.statistics.row_count == 7
    assert result.statistics.record_batch_count == 3
    assert result.statistics.compression_codecs == %{lz4_frame: 4}
  end

  test "legacy 4-byte framing and V4 stream metadata" do
    result = parse(fixture("legacy"))
    assert result.complete
    assert result.eos.length == 4
    assert Enum.all?(result.messages, &(&1.framing == :legacy))
    assert result.statistics.row_count == 3
    stream = parse(fixture("legacy-stream"))
    assert stream.complete
    assert stream.encoding == :stream
    assert Enum.all?(stream.messages, &(&1.version == :v4 and &1.framing == :legacy))
    assert [_, %{details: %{field_nodes: [%{length: 3, null_count: 1}]}}] = stream.messages
  end

  test "PyArrow V4 file version mismatch is reported without losing batch metadata" do
    result = parse(fixture("v4"))
    refute result.complete
    assert result.footer.version == :v5
    assert hd(result.messages).version == :v4
    assert result.statistics.row_count == 3
    assert result.warnings == [:arrow_footer_version_mismatch]
  end

  test "variadic binary view and run-end-encoded batch buffer counts" do
    result = parse(fixture("variadic"))
    assert result.complete
    assert result.schema.total_fields == 4
    assert result.schema.expected_buffers == 6
    assert result.schema.variadic_field_count == 1

    assert [
             _,
             %{
               details: %{
                 row_count: 3,
                 field_node_count: 4,
                 buffer_count: 7,
                 variadic_buffer_counts: [1]
               }
             }
           ] = result.messages
  end

  test "empty and all-types schema-only files" do
    empty = parse(fixture("empty"))
    assert empty.complete
    assert empty.schema.field_count == 0
    assert empty.statistics.row_count == 0
    assert empty.statistics.message_count == 1
    types = parse(fixture("types"))
    assert types.complete
    assert types.schema.field_count == 34
    assert types.schema.total_fields == 49
    assert types.schema.expected_field_nodes == 48
    assert types.schema.expected_buffers == 97
    assert types.schema.variadic_field_count == 2
    assert types.statistics.record_batch_count == 0
  end

  test "footer block mismatch and out-of-bounds offset detected" do
    bytes = fixture("nested")
    result = parse(bytes)
    root = footer_table(bytes, result.footer)
    assert {:ok, vector} = FlatBuffer.vector(root, 3, 24)
    offset = result.footer.offset + vector.pos
    changed = parse(patch(bytes, offset, <<8::little-64>>))
    assert :arrow_footer_block_mismatch in changed.warnings
    out = parse(patch(bytes, offset, <<0x7FFFFFFFFFFFFFFF::little-64>>))
    assert out.warnings == [:arrow_footer_block_out_of_bounds]
  end

  test "record buffer range cannot exceed the declared body" do
    bytes = fixture("nested")
    result = parse(bytes)
    record = Enum.find(result.messages, &(&1.type == :record_batch))

    assert {:ok, root} =
             FlatBuffer.root(binary_part(bytes, record.metadata_offset, record.metadata_length))

    assert {:ok, header} = FlatBuffer.table(root, 2)
    assert {:ok, buffers} = FlatBuffer.vector(header, 2, 16)

    altered =
      patch(bytes, record.metadata_offset + buffers.pos, <<record.body_length + 1::little-64>>)

    assert :arrow_buffer_out_of_bounds in parse(altered).warnings
    # Body contents are deliberately not decoded or verified.
    changed_body = patch(bytes, record.body_offset, :binary.copy(<<0xFF>>, record.body_length))
    assert parse(changed_body) == result
  end

  test "invalid lengths, footer magic, malformed roots and truncated stream prefixes" do
    bytes = fixture("nested")
    assert parse(File.read!("priv/test.arrow")).warnings == [:arrow_invalid_footer_length]

    assert parse(patch(bytes, byte_size(bytes) - 10, <<0x7FFFFFFF::little-32>>)).warnings == [
             :arrow_footer_limit
           ]

    assert parse(patch(bytes, byte_size(bytes) - 6, "BADMAG")).warnings == [
             :arrow_footer_magic_mismatch
           ]

    assert parse(patch(bytes, 12, <<0x7FFFFFFF::little-32>>)).warnings != []

    for n <- [6, 8, 20, byte_size(bytes) - 1] do
      refute parse(binary_part(bytes, 0, n)).complete
    end

    assert FormatParser.parse(<<0xFFFFFFFF::little-32, 0x7FFFFFFF::little-32>>) ==
             {:error, "Unknown"}

    stream = fixture("stream")
    assert FormatParser.parse(binary_part(stream, 0, 7)) == {:error, "Unknown"}
    refute parse(binary_part(stream, 0, byte_size(stream) - 1)).complete
  end
end
