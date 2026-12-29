defmodule FormatParser.DeflateScanTest do
  use ExUnit.Case, async: true

  import Bitwise
  alias FormatParser.Archive.DeflateScan

  # Raw streams generated independently using Python zlib (-15 window bits).
  @fixed Base.decode16!("F348CDC9C95728CF2FCA495154F018E58C724639A39C91CD0100")
  @dynamic Base.decode16!(
             "EDC4470100000804A04CE7E85FCD06268007A99E8D244992244992244992244992244992244992244992F477"
           )

  defp bits(fields) do
    {value, width} =
      Enum.reduce(fields, {0, 0}, fn {n, size}, {acc, at} ->
        {acc + (n <<< at), at + size}
      end)

    <<value::little-unsigned-size(div(width + 7, 8) * 8)>>
  end

  test "independent raw fixed and dynamic streams end exactly before trailing bytes" do
    for {stream, size, type} <- [{@fixed, 1300, :fixed}, {@dynamic, 15_000, :dynamic}] do
      assert {:ok, result} = DeflateScan.scan(stream <> <<1, 2, 3, 0xFF, 0xFF>>)
      assert result.compressed_size == byte_size(stream)
      assert result.uncompressed_size == size
      assert result.blocks[type] == 1
      assert result.literal_count > 0
      assert result.match_count > 0
      assert result.stored_bytes == 0
      assert result.padding_bits in 0..7
    end
  end

  test "stored blocks skip bytes and allow a following block to reference their output" do
    stored = <<0, 3::little-16, 0xFFFC::little-16, "abc">>
    # Fixed final block, length 3 (257), distance 3 (2), EOB (256).
    latter = bits([{3, 3}, {64, 7}, {8, 5}, {0, 7}])

    assert {:ok, result} = DeflateScan.scan(stored <> latter <> "trailer")
    assert result.compressed_size == byte_size(stored <> latter)
    assert result.uncompressed_size == 6
    assert result.blocks == %{stored: 1, fixed: 1, dynamic: 0}
    assert result.stored_bytes == 3
    assert result.match_count == 1
    assert result.literal_count == 0
  end

  test "terminal partial byte and stored alignment padding are ignored" do
    assert {:ok, %{compressed_size: 2, uncompressed_size: 0, padding_bits: 6}} =
             DeflateScan.scan(<<3, 252, 1, 2>>)

    assert {:ok, %{compressed_size: 5, uncompressed_size: 0, padding_bits: 0}} =
             DeflateScan.scan(<<0xF9, 0, 0, 255, 255, 1, 2>>)
  end

  test "all truncated prefixes of compressed streams fail without guessing the end" do
    for stream <- [@fixed, @dynamic] do
      for n <- 0..(byte_size(stream) - 1) do
        assert {:error, _} = DeflateScan.scan(binary_part(stream, 0, n))
      end
    end

    assert {:error, :deflate_truncated} = DeflateScan.scan(<<1, 3, 0, 252, 255, "ab">>)
  end

  test "reserved BTYPE, invalid LEN/NLEN, reserved symbols, and impossible references" do
    assert {:error, :deflate_reserved_block} = DeflateScan.scan(<<7>>)
    assert {:error, :deflate_stored_length} = DeflateScan.scan(<<1, 1, 0, 0, 0, 0>>)

    assert {:error, :deflate_invalid_distance} =
             DeflateScan.scan(bits([{3, 3}, {64, 7}, {0, 5}, {0, 7}]))

    assert {:error, :deflate_reserved_symbol} =
             DeflateScan.scan(bits([{3, 3}, {99, 8}, {0, 7}]))

    assert {:error, :deflate_reserved_symbol} =
             DeflateScan.scan(bits([{3, 3}, {64, 7}, {15, 5}, {0, 7}]))
  end

  test "oversubscribed/incomplete code-length trees, leading repeat, and reserved HLIT" do
    header = [{5, 3}, {0, 5}, {0, 5}, {0, 4}]
    oversubscribed = [{1, 3}, {1, 3}, {1, 3}, {0, 3}]
    incomplete = [{0, 3}, {0, 3}, {0, 3}, {1, 3}]
    leading_repeat = [{1, 3}, {0, 3}, {0, 3}, {1, 3}, {1, 1}]

    for malformed <- [oversubscribed, incomplete, leading_repeat] do
      assert {:error, :deflate_invalid_tree} = DeflateScan.scan(bits(header ++ malformed))
    end

    assert {:error, :deflate_invalid_tree} =
             DeflateScan.scan(bits([{5, 3}, {30, 5}, {0, 5}, {0, 4}]))
  end

  test "single-bit end-of-block and an empty distance tree encode a valid empty stream" do
    # Code-length tree: symbol 0 has one bit; symbols 1 and 18 have two.
    lengths = [0, 0, 2, 1] ++ List.duplicate(0, 13) ++ [2]

    fields =
      [{5, 3}, {0, 5}, {0, 5}, {14, 4}] ++
        Enum.map(lengths, &{&1, 3}) ++
        [{3, 2}, {127, 7}, {3, 2}, {107, 7}, {1, 2}, {0, 1}, {0, 1}]

    empty = bits(fields)
    assert {:ok, %{uncompressed_size: 0, compressed_size: size}} = DeflateScan.scan(empty)
    assert size == byte_size(empty)
  end

  test "symbol and block budgets bound even small repetitive or empty streams" do
    assert {:ok, %{symbols: used}} = DeflateScan.scan(@dynamic)
    assert {:ok, _} = DeflateScan.scan(@dynamic, used)
    assert {:error, :deflate_symbol_limit} = DeflateScan.scan(@dynamic, used - 1)
    assert {:error, :deflate_symbol_limit} = DeflateScan.scan(@dynamic, 0)
    empty = <<0, 0, 0, 255, 255>>
    assert {:error, :deflate_block_limit} = DeflateScan.scan(:binary.copy(empty, 8193))
  end

  test "seeded malformed bit patterns remain safe" do
    :rand.seed(:exsss, {42, 17, 100})

    for _ <- 1..300 do
      bytes = :binary.list_to_bin(for _ <- 1..40, do: :rand.uniform(256) - 1)

      case DeflateScan.scan(bytes, 100) do
        {:ok, result} ->
          assert result.compressed_size <= byte_size(bytes)
          assert result.symbols <= 100

        {:error, reason} ->
          assert is_atom(reason)
      end
    end
  end
end
