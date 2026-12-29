defmodule FormatParser.ThriftCompactTest do
  use ExUnit.Case, async: true

  import Bitwise
  alias FormatParser.Data.ThriftCompact

  # Generated independently with Apache Thrift Python 0.25 TCompactProtocol.
  @vector Base.decode16!(
            "1112138014FFFF0315FEFFFFFF0F16FFFFFFFFFFFFFFFFFF01170000000000000AC01807FF0068656C6C6F19F4100F0D0B090705030100020406080A0C0E1A310102011B028C05616C70686116010004626574611604001C05051403FEFF037F0017000000000000F87F17000000000000F07F17000000000000F0FF0601FEFFFFFFFFFFFFFFFF0100"
          )

  defp uint(value) when value < 128, do: <<value>>
  defp uint(value), do: <<bor(band(value, 127), 128), uint(value >>> 7)::binary>>

  test "independent compact wire vector covers primitive, nested and collection field types" do
    assert {:ok, fields, 137} = ThriftCompact.read(@vector <> "trailing")
    assert fields[-1] == 9_223_372_036_854_775_807
    assert fields[1] == true and fields[2] == false
    assert fields[3] == -128
    assert fields[4] == -32_768
    assert fields[5] == 2_147_483_647
    assert fields[6] == -9_223_372_036_854_775_808
    assert fields[7] == -3.25
    assert fields[8] == <<255, 0, "hello">>
    assert fields[9] == Enum.to_list(-8..7)
    assert fields[10] == [true, false, true]
    assert fields[11] == [{"alpha", %{1 => -1}}, {"beta", %{1 => 2}}]
    assert fields[12] == %{-3 => 10, 32_767 => 127}
    assert fields[13] == %{nonfinite: :nan, bits: 0x7FF8000000000000}
    assert fields[14] == %{nonfinite: :positive_infinity, bits: 0x7FF0000000000000}
    assert fields[15] == %{nonfinite: :negative_infinity, bits: 0xFFF0000000000000}
  end

  test "empty map/list/set and fixed binary UUID protocol type" do
    uuid = :binary.list_to_bin(Enum.to_list(0..15))
    bytes = <<0x19, 5, 0x1A, 8, 0x1B, 0, 0x1D, uuid::binary, 0>>

    assert {:ok, %{1 => [], 2 => [], 3 => [], 4 => {:uuid, ^uuid}}, 24} =
             ThriftCompact.read(bytes)

    assert {:ok, %{}, 1} = ThriftCompact.read(<<0, 0xFF, 0xFF>>)
  end

  test "out-of-order signed field IDs and independently reset nested delta state" do
    # Field 1 -> nested struct, field -1 in outer struct with explicit ID.
    bytes = <<0x1C, 0x15, 2, 0, 0x05, 1, 4, 0x15, 6, 0>>
    assert {:ok, %{1 => %{1 => 1}, -1 => 2, 0 => 3}, 10} = ThriftCompact.read(bytes)
  end

  test "duplicate field IDs, reserved types, field-ID overflow and invalid STOP" do
    duplicate = <<0x15, 2, 0x05, 2, 4, 0>>
    assert {:error, :thrift_duplicate_field} = ThriftCompact.read(duplicate)
    assert {:error, :thrift_invalid_stop} = ThriftCompact.read(<<0x10, 0>>)
    assert {:error, :thrift_unknown_type} = ThriftCompact.read(<<0x1E, 0>>)
    assert {:error, :thrift_unknown_type} = ThriftCompact.read(<<0x19, 0x10, 0>>)
    assert {:error, :thrift_unknown_type} = ThriftCompact.read(<<0x1B, 1, 0xE5, 0>>)

    first = <<0x05, 0xFE, 0xFF, 0x03, 0>>
    assert {:error, :thrift_field_id_overflow} = ThriftCompact.read(first <> <<0x15, 0, 0>>)
  end

  test "noncanonical and overflowing width-specific varints are rejected" do
    assert {:error, :thrift_noncanonical_varint} = ThriftCompact.read(<<0x15, 0x80, 0, 0>>)
    assert {:error, :thrift_varint_overflow} = ThriftCompact.read(<<0x14, 0xFF, 0xFF, 4, 0>>)

    assert {:error, :thrift_varint_overflow} =
             ThriftCompact.read(<<0x15, 0xFF, 0xFF, 0xFF, 0xFF, 16, 0>>)

    assert {:error, :thrift_varint_overflow} =
             ThriftCompact.read(<<0x16, :binary.copy(<<0xFF>>, 9)::binary, 2, 0>>)

    assert {:error, :thrift_varint_overflow} =
             ThriftCompact.read(<<0x16, :binary.copy(<<0x80>>, 10)::binary, 0>>)

    assert {:error, :thrift_invalid_boolean} = ThriftCompact.read(<<0x19, 0x11, 3, 0>>)
  end

  test "all truncated prefixes of an independent valid struct are rejected" do
    for n <- 0..(byte_size(@vector) - 1) do
      assert {:error, _} = ThriftCompact.read(binary_part(@vector, 0, n))
    end
  end

  test "hard input, binary, token and nesting ceilings before allocation" do
    assert {:error, :thrift_input_limit} = ThriftCompact.read(:binary.copy(<<0>>, 8_388_609))
    assert {:error, :thrift_binary_limit} = ThriftCompact.read(<<0x18, uint(1_048_577)::binary>>)

    assert {:error, :thrift_token_limit} =
             ThriftCompact.read(<<0x19, 0xF5, uint(100_000)::binary>>)

    assert {:error, :thrift_token_limit} = ThriftCompact.read(<<0x1B, uint(50_000)::binary>>)

    nested = :binary.copy(<<0x1C>>, 33) <> :binary.copy(<<0>>, 34)
    assert {:error, :thrift_depth_limit} = ThriftCompact.read(nested)

    within = :binary.copy(<<0x1C>>, 32) <> :binary.copy(<<0>>, 33)
    assert {:ok, _, 65} = ThriftCompact.read(within)
  end

  test "token budget is cumulative across fields and nested collection elements" do
    list = <<0x19, 0xFC, uint(50_000)::binary, :binary.copy(<<0>>, 50_000)::binary>>
    second = <<0x19, 0xFC, uint(50_000)::binary>>
    assert {:error, :thrift_token_limit} = ThriftCompact.read(list <> second)
  end

  test "seeded malformed compact bit patterns do not leak exceptions" do
    :rand.seed(:exsss, {42, 17, 100})

    for _ <- 1..400 do
      bytes = :binary.list_to_bin(for _ <- 1..40, do: :rand.uniform(256) - 1)

      case ThriftCompact.read(bytes) do
        {:ok, fields, consumed} -> assert(is_map(fields) and consumed <= byte_size(bytes))
        {:error, reason} -> assert(is_atom(reason))
      end
    end
  end
end
