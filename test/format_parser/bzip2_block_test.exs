defmodule FormatParser.Bzip2BlockTest do
  use ExUnit.Case, async: true

  alias FormatParser.Archive.Bzip2Block

  # Python bz2 generated streams, without their BZh9 stream headers.
  @banana Base.decode16!("314159265359EFB6EC0100000181003001200030CC0C7A885E2EE48A70A121DF6DD802")
  @repeated Base.decode16!(
              "314159265359C458CDC40000038402A00008000008200020A93D4198B6A078BB9229C2848622C66E20"
            )
  @longer Base.decode16!(
            "314159265359FDE95DC90000C795806000004006049080200050832620295468F28E88B08BC22E116117A45A45A45C117C45A45845F8BB9229C28487EF4AEE48"
          )

  defp scan(bytes, offset \\ 0, cap \\ 900_000, work \\ 2_000_000),
    do: Bzip2Block.scan(bytes, offset, cap, work)

  defp patch(bytes, offset, width, value) do
    <<prefix::bitstring-size(^offset), _::size(^width), suffix::bitstring>> = bytes
    <<prefix::bitstring, value::size(width), suffix::bitstring>>
  end

  defp next_marker(bytes, offset) do
    <<_::bitstring-size(^offset), marker::48, _::bitstring>> = bytes
    marker
  end

  test "independent banana block: exact BWT, CRC, original pointer and bit boundary" do
    assert {:ok, result} = scan(@banana <> "trailer")
    assert result.bwt == "nnbaaa"
    assert result.bwt_size == 6
    assert result.crc32 == 0xEFB6EC01
    assert result.original_pointer == 3
    assert result.randomized == false
    assert result.alphabet_size == 3
    assert result.next_bit == 199
    assert result.huffman_groups == 2
    assert result.selectors == 1
    assert result.selectors_used == 1
    assert result.mtf_symbols == 6
    assert result.header_size_bits == 187
    assert next_marker(@banana, result.next_bit) == 0x177245385090
  end

  test "RLE2 expansion stops at the transformed block; original RLE1 payload not expanded" do
    assert {:ok, result} = scan(@repeated)
    # 2,000 identical bytes become eight RLE1 groups, then BWT.
    expected = :binary.copy(<<251>>, 7) <> <<211>> <> :binary.copy("A", 32)
    assert result.bwt == expected
    assert result.bwt_size == 40
    assert result.original_pointer == 7
    assert result.next_bit == 245
    assert result.crc32 == 0xC458CDC4
    assert next_marker(@repeated, result.next_bit) == 0x177245385090
  end

  test "non-byte-aligned markers and selector changes at fifty symbols" do
    shifted = <<5::3, @longer::binary, 0::5>>
    assert {:ok, result} = scan(shifted, 3)
    assert result.bwt_size == 1300
    assert result.selectors == 2
    assert result.selectors_used == 2
    assert result.mtf_symbols == 86
    assert result.next_bit == 432
    assert next_marker(shifted, result.next_bit) == 0x177245385090
  end

  test "randomized header flag is reported but the block remains transformed" do
    assert {:ok, %{randomized: true, bwt: "nnbaaa"}} = scan(patch(@banana, 80, 1, 1))
  end

  test "invalid marker, original pointer, alphabet, selector groups and unary indices" do
    assert {:error, :bzip2_invalid_block_marker} = scan(patch(@banana, 0, 48, 0))
    assert {:error, :bzip2_original_pointer} = scan(patch(@banana, 81, 24, 6))
    assert {:error, :bzip2_empty_alphabet} = scan(patch(@banana, 105, 16, 0))
    assert {:error, :bzip2_invalid_selectors} = scan(patch(@banana, 137, 3, 7))
    assert {:error, :bzip2_invalid_selectors} = scan(patch(@banana, 140, 15, 0))
    assert {:error, :bzip2_invalid_selectors} = scan(patch(@banana, 155, 2, 3))
  end

  test "invalid and oversubscribed Huffman code lengths" do
    assert {:error, :bzip2_invalid_huffman_tree} = scan(patch(@banana, 157, 5, 0))
    assert {:error, :bzip2_invalid_huffman_tree} = scan(patch(@banana, 157, 5, 21))

    over = @banana |> patch(157, 5, 1) |> patch(162, 5, 0)
    assert {:error, :bzip2_invalid_huffman_tree} = scan(over)
  end

  test "block and work budgets enforced before returning any transformed data" do
    assert {:error, :bzip2_block_limit} = scan(@repeated, 0, 39)
    assert {:ok, %{bwt_size: 40, symbols: used}} = scan(@repeated, 0, 40)
    assert {:error, :bzip2_work_limit} = scan(@repeated, 0, 40, used - 1)
    assert {:ok, %{bwt_size: 40}} = scan(@repeated, 0, 40, used)
    assert {:error, :bzip2_block_limit} = scan(@banana, 0, 900_001)
  end

  test "all truncated prefixes before EOB are rejected" do
    for {stream, bit_end} <- [{@banana, 199}, {@repeated, 245}, {@longer, 429}] do
      for n <- 0..(div(bit_end + 7, 8) - 1) do
        assert {:error, _} = scan(binary_part(stream, 0, n))
      end
    end
  end

  test "seeded malformed block bodies never leak an exception" do
    :rand.seed(:exsss, {42, 17, 100})

    for _ <- 1..300 do
      bytes =
        <<0x314159265359::48,
          :binary.list_to_bin(for _ <- 1..60, do: :rand.uniform(256) - 1)::binary>>

      case scan(bytes, 0, 100, 500) do
        {:ok, result} ->
          assert result.bwt_size <= 100
          assert result.next_bit <= bit_size(bytes)
          assert result.symbols <= 500

        {:error, reason} ->
          assert is_atom(reason)
      end
    end
  end
end
