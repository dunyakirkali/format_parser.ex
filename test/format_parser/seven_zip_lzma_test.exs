defmodule FormatParser.SevenZipLZMATest do
  use ExUnit.Case, async: true

  alias FormatParser.Archive.SevenZipLZMA

  @props <<93, 4096::little-32>>
  # Golden vectors encoded by Python's liblzma (FORMAT_RAW, 4 KiB dictionary).
  @lzma1 Base.decode16!("00241949986F1019C6D731EB36D842BCE1312A65396E6BDB8C1A85FFFFD57F0000")
  @lzma2 Base.decode16!("E00513001B5D00241949986F1019C6D731EB36D842BCE1312A65396E6BDB2EC9320000")

  test "independent raw LZMA1 and LZMA2 streams with overlapping matches" do
    expected = :binary.copy("Hello world! ", 100)
    assert {:ok, ^expected} = SevenZipLZMA.decode(:lzma1, @props, @lzma1, byte_size(expected))
    assert {:ok, ^expected} = SevenZipLZMA.decode(:lzma2, <<0>>, @lzma2, byte_size(expected))
  end

  test "literal and position contexts, long-distance matches and many output chunks" do
    # lc=2, lp=2, pb=4
    encoded =
      Base.decode16!(
        "000000403F2F25D6A7A3308050899ED35C61E5BF85D6CF2D84E87FFD2D2672D315E24C192C643C47AACEB8156FF9F492992B5B3DF18955CF3D9D19DF9B67BCD679A48626D22A7B87CCFA97D9CD88BAA1BE042CB615A05729D4C2FFCD7BC0BE0197B2173CF87739383B1C5D6208C10786545B2112BB8068FC65E2FEEB8BA57E59729A46CF1549F5272F9C97413CFC152106E2E2360ACAF76B0D370FD64F5810C6C809D0CBAC8F1FC2AAA8FCF4A2ABE3B00E9F51622EB2D2599979E837776280FB35B35FB883C00F5C1BF544DD613F4BB107178A8A9939579B56A153196FEE6886DAA5BA3A0C9DFBA05AA148C0B0F2FD38D5724EFD087F4633AB77E4FBC783F7D0CEC01F76F359242A72BEBAD1C2236C93B24E599D287A9D0BA377E1FB9E8AC5D92AF75A841363945F2A9CFFCFC1ED21C0C694A26AD8ACDAA519FA04E7AC5395E2DA37381964BC596A78E82EB03C55EFFFFFF6D0AD20"
      )

    expected = :binary.copy(:binary.list_to_bin(Enum.to_list(0..255)), 100)

    assert {:ok, ^expected} =
             SevenZipLZMA.decode(:lzma, <<200, 4096::little-32>>, encoded, byte_size(expected))
  end

  test "LZMA2 dictionary resets and raw chunks" do
    raw_chunks = <<1, 0, 2, "abc", 2, 0, 0, "d">>
    stream = raw_chunks <> @lzma2
    expected = "abcd" <> :binary.copy("Hello world! ", 100)
    assert {:ok, ^expected} = SevenZipLZMA.decode(:lzma2, <<0>>, stream, byte_size(expected))
    assert :error = SevenZipLZMA.decode(:lzma2, <<0>>, <<2, 0, 0, "x", 0>>, 1)
    assert :error = SevenZipLZMA.decode(:lzma2, <<0>>, <<1, 0, 0, "x", 0x80, 0, 0, 0, 0, 0>>, 2)
  end

  test "every truncated prefix, wrong size and trailing bytes are rejected" do
    for {method, props, compressed} <- [{:lzma, @props, @lzma1}, {:lzma2, <<0>>, @lzma2}] do
      for n <- 0..(byte_size(compressed) - 1) do
        assert :error = SevenZipLZMA.decode(method, props, binary_part(compressed, 0, n), 1300)
      end

      for wrong <- [1299, 1301] do
        assert :error = SevenZipLZMA.decode(method, props, compressed, wrong)
      end

      assert :error = SevenZipLZMA.decode(method, props, compressed <> <<1>>, 1300)
    end
  end

  test "hard resource bounds and malformed coder properties" do
    assert :error = SevenZipLZMA.decode(:lzma1, @props, @lzma1, 524_289)
    assert :error = SevenZipLZMA.decode(:lzma1, @props, :binary.copy(<<0>>, 2_097_153), 0)
    assert :error = SevenZipLZMA.decode(:lzma1, <<225, 0::32>>, @lzma1, 1300)
    assert :error = SevenZipLZMA.decode(:lzma1, <<8, 0::32>>, @lzma1, 1300)
    assert :error = SevenZipLZMA.decode(:lzma2, <<41>>, @lzma2, 1300)
    assert :error = SevenZipLZMA.decode(:lzma2, <<0>>, <<0xFF, 0xFF, 0xFF, 0, 0, 93, 0>>, 16)
  end

  test "malformed fixed-length range streams never leak exceptions" do
    :rand.seed(:exsss, {42, 17, 100})

    for _ <- 1..100 do
      data = <<0, :binary.list_to_bin(for _ <- 1..40, do: :rand.uniform(256) - 1)::binary>>
      assert SevenZipLZMA.decode(:lzma1, @props, data, 32) == :error
    end
  end
end
