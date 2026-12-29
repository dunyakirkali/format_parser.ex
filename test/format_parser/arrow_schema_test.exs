defmodule FormatParser.ArrowSchemaTest do
  use ExUnit.Case, async: true
  alias FormatParser.Data.{ArrowSchema, FlatBuffer}

  defp schema_bytes(file) do
    bytes = File.read!(file)
    <<length::little-32>> = binary_part(bytes, byte_size(bytes) - 10, 4)
    binary_part(bytes, byte_size(bytes) - 10 - length, length)
  end

  defp schema_table(bytes) do
    {:ok, footer} = FlatBuffer.root(bytes)
    {:ok, schema} = FlatBuffer.table(footer, 1)
    schema
  end

  defp read(file), do: file |> schema_bytes() |> schema_table() |> ArrowSchema.parse()

  # Offsets independently inspected in the nested fixture's schema footer.
  defp patch(bytes, offset, value) do
    size = byte_size(value)

    binary_part(bytes, 0, offset) <>
      value <> binary_part(bytes, offset + size, byte_size(bytes) - offset - size)
  end

  test "independently generated nested IPC schema: dictionary, nullable fields, metadata, physical counts" do
    assert {:ok, result} = read("priv/test-arrow-nested.arrow")
    assert result.endianness == :little
    assert result.field_count == 8
    assert result.total_fields == 14
    assert result.expected_field_nodes == 14
    assert result.expected_buffers == 28
    assert result.variadic_field_count == 0
    assert result.dictionary_ids == [0]
    assert [%{id: 0, value_layout: %{nodes: 1, buffers: 3}}] = result.dictionaries
    assert Enum.map(result.fields, & &1.name) == ~w(id label nested price time binary tags large)

    assert Enum.any?(
             result.custom_metadata,
             &(&1.key == "secret_metadata" and &1.value_bytes == 22)
           )

    refute Enum.any?(result.custom_metadata, &Map.has_key?(&1, :value))

    assert Enum.find(result.fields, &(&1.name == "price")).type == %{
             id: 7,
             name: :decimal,
             bit_width: 128,
             precision: 8,
             scale: 2
           }
  end

  test "all 26 supported union types, nested dictionary value schema, raw binary metadata length" do
    assert {:ok, result} = read("priv/test-arrow-types.arrow")
    assert result.field_count == 34
    assert result.total_fields == 49
    assert result.expected_field_nodes == 48
    assert result.expected_buffers == 97
    assert result.variadic_field_count == 2

    assert result.fields |> Enum.map(& &1.type.id) |> Enum.uniq() |> Enum.sort() ==
             Enum.to_list(1..26)

    assert [
             %{
               value_type: %{name: :list},
               index_type: %{bit_width: 16, signed: true},
               ordered: true,
               value_layout: %{nodes: 2, buffers: 4}
             }
           ] = result.dictionaries

    assert Enum.at(result.fields, 19).type == %{
             id: 14,
             name: :union,
             mode: :dense,
             type_ids: [3, 9]
           }

    assert Enum.at(result.fields, 9).type.scale == -2
    assert Enum.at(result.fields, 23).type.keys_sorted

    assert [%{key: "original_schema", value_bytes: 13}, %{key: "binary-value", value_bytes: 3}] =
             result.custom_metadata

    refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ "private-value"
  end

  test "variadic and run-end encoded buffers use physical minimum layout only" do
    assert {:ok,
            %{
              field_count: 2,
              expected_field_nodes: 4,
              expected_buffers: 6,
              variadic_field_count: 1
            }} =
             read("priv/test-arrow-variadic.arrow")
  end

  test "unknown type IDs are explicit and unknown schema layouts are not guessed" do
    bytes = patch(schema_bytes("priv/test-arrow-nested.arrow"), 1107, <<127>>)
    assert {:ok, result} = ArrowSchema.parse(schema_table(bytes))
    assert hd(result.fields).type == %{id: 127, name: :unknown}
    assert result.expected_buffers == nil
    assert result.expected_field_nodes == nil
  end

  test "invalid known type and integer widths fail rather than being guessed" do
    original = schema_bytes("priv/test-arrow-nested.arrow")
    bytes = patch(original, 1107, <<0>>)
    assert {:error, :arrow_missing_field_type} = ArrowSchema.parse(schema_table(bytes))
    bytes = patch(original, 1204, <<3::little-32>>)
    assert {:error, :arrow_invalid_integer_width} = ArrowSchema.parse(schema_table(bytes))
  end

  test "oversized vector and invalid references are rejected before traversal" do
    original = schema_bytes("priv/test-arrow-nested.arrow")
    bytes = patch(original, 360, <<100_001::little-32>>)
    assert {:error, :flatbuffer_vector_extent} = ArrowSchema.parse(schema_table(bytes))
    bytes = patch(original, 224, <<0xFFFFFFFF::little-32>>)
    assert {:error, :flatbuffer_offset} = ArrowSchema.parse(schema_table(bytes))
  end
end
