defmodule FormatParser.Data.FlatBufferTest do
  use ExUnit.Case, async: true

  alias FormatParser.Data.FlatBuffer, as: FB

  test "scalar, absent defaults, UTF-8 string and vector values" do
    assert {:ok, table} = FB.root(sample())
    assert FB.scalar(table, 0, :i32) == {:ok, -123}
    assert FB.scalar(table, 1, :bool) == {:ok, true}
    assert FB.scalar(table, 9, :i32, 99) == {:ok, 99}
    assert FB.string(table, 2) == {:ok, "abc"}
    assert FB.table(table, 9) == {:ok, nil}
    assert FB.string(table, 9) == {:ok, nil}
    assert FB.vector(table, 9, 4) == {:ok, nil}
    assert {:ok, vector} = FB.vector(table, 3, 4)
    assert vector.count == 3
    assert FB.element_scalar(vector, 0, :i32) == {:ok, 10}
    assert FB.element_scalar(vector, 2, :i32) == {:ok, -30}
    assert FB.element_struct(vector, 1) == {:ok, <<20::little-32>>}
    assert {:error, _} = FB.element_scalar(vector, 3, :i32)
    assert {:error, _} = FB.element_scalar(vector, 0, :i16)
  end

  test "a reused vtable can follow its table with a signed negative offset" do
    bytes =
      <<8::little-32, 0::32, -8::little-signed-32, 42::little-32, 6::little-16, 8::little-16,
        4::little-16>>

    assert {:ok, table} = FB.root(bytes)
    assert table.vtable == 16
    assert FB.scalar(table, 0, :u32) == {:ok, 42}
  end

  test "float values and nonfinite descriptors never raise or return unsupported VM floats" do
    for {bits, expected} <- [
          {0x3FF8000000000000, 1.5},
          {0x7FF0000000000000, :positive_infinity},
          {0xFFF0000000000000, :negative_infinity},
          {0x7FF0000000000001, :nan}
        ] do
      bytes =
        <<16::little-32, 6::little-16, 16::little-16, 8::little-16, 0::48, 12::little-32, 0::32,
          bits::little-64>>

      assert {:ok, table} = FB.root(bytes)
      assert FB.scalar(table, 0, :f64) == {:ok, expected}
    end
  end

  test "malformed root, signed table offsets and extents cannot access arbitrary bytes" do
    for bytes <- [
          <<>>,
          <<0::32>>,
          <<0xFFFFFFFF::little-32>>,
          patch(sample(), 16, <<0::32>>),
          patch(sample(), 16, <<0x7FFFFFFF::little-32>>),
          patch(sample(), 4, <<11::little-16>>),
          patch(sample(), 6, <<0xFFFF::little-16>>),
          patch(sample(), 4, <<14::little-16>>)
        ] do
      assert {:error, _} = FB.root(bytes)
    end
  end

  test "field width is bounded by the table object not just by the whole buffer" do
    assert {:ok, table} = FB.root(patch(sample(), 8, <<19::little-16>>))
    assert {:error, :flatbuffer_field_extent} = FB.scalar(table, 0, :i32)
    assert {:ok, table} = FB.root(patch(sample(), 10, <<0::16>>))
    assert FB.scalar(table, 1, :bool, false) == {:ok, false}
    assert {:ok, table} = FB.root(patch(sample(), 24, <<2>>))
    assert FB.scalar(table, 1, :bool) == {:error, :flatbuffer_bool}
  end

  test "malformed offsets, invalid UTF-8, missing terminators and huge vectors are rejected" do
    for {offset, replacement} <- [
          {28, <<0::32>>},
          {28, <<4::little-32>>},
          {28, <<0xFFFFFFFF::little-32>>},
          {40, <<0xFFFFFFFF::little-32>>},
          {44, <<0xFF>>},
          {47, <<1>>}
        ] do
      assert {:ok, table} = FB.root(patch(sample(), offset, replacement))
      assert {:error, _} = FB.string(table, 2)
    end

    assert {:ok, table} = FB.root(patch(sample(), 48, <<100_001::little-32>>))
    assert FB.vector(table, 3, 4) == {:error, :flatbuffer_vector_extent}
    assert {:ok, table} = FB.root(binary_part(sample(), 0, 63))
    assert FB.vector(table, 3, 4) == {:error, :flatbuffer_vector_extent}
    assert FB.vector(table, 3, 257) == {:error, :flatbuffer_element_width}
  end

  test "string length validates opaque byte metadata without requiring UTF-8" do
    assert {:ok, table} = FB.root(patch(sample(), 44, <<0xFF, 0, 0xFE>>))
    assert FB.string(table, 2) == {:error, :flatbuffer_string}
    assert FB.string_length(table, 2) == {:ok, 3}
    assert FB.string_length(table, 9) == {:ok, nil}

    for {offset, replacement} <- [{40, <<0xFFFFFFFF::little-32>>}, {47, <<1>>}] do
      assert {:ok, table} = FB.root(patch(sample(), offset, replacement))
      assert FB.string_length(table, 2) == {:error, :flatbuffer_string}
    end
  end

  test "PyArrow file footer verifies real tables and vector structs" do
    bytes = File.read!("priv/test-arrow-nested.arrow")
    size = byte_size(bytes)
    <<length::little-32, "ARROW1">> = binary_part(bytes, size - 10, 10)
    assert {:ok, footer} = FB.root(binary_part(bytes, size - 10 - length, length))
    assert FB.scalar(footer, 0, :i16) == {:ok, 4}
    assert {:ok, schema} = FB.table(footer, 1)
    assert {:ok, fields} = FB.vector(schema, 1, 4)
    assert fields.count == 8

    names =
      for index <- 0..7 do
        assert {:ok, field} = FB.element_table(fields, index)
        assert {:ok, name} = FB.string(field, 0)
        name
      end

    assert names == ~w(id label nested price time binary tags large)
    assert {:ok, blocks} = FB.vector(footer, 3, 24)
    assert blocks.count == 3

    assert {:ok,
            <<offset::little-64, metadata_length::little-32, _padding::32,
              body_length::little-64>>} = FB.element_struct(blocks, 0)

    # Independent File.fbs wire inspection of the first Block struct.
    assert {offset, metadata_length, body_length} == {1320, 864, 600}
  end

  defp sample do
    <<16::little-32, 12::little-16, 20::little-16, 4::little-16, 8::little-16, 12::little-16,
      16::little-16, 12::little-32, -123::little-signed-32, 1, 0::24, 12::little-32,
      16::little-32, 0::32, 3::little-32, "abc", 0, 3::little-32, 10::little-32, 20::little-32,
      -30::little-signed-32>>
  end

  defp patch(bytes, offset, replacement) do
    count = byte_size(replacement)
    <<head::binary-size(^offset), _::binary-size(^count), tail::binary>> = bytes
    head <> replacement <> tail
  end
end
