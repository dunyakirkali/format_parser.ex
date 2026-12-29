defmodule FormatParser.XZVerifyTest do
  use ExUnit.Case, async: true

  alias FormatParser.Archive.XZVerify

  @lzma2 %{id: 0x21, properties: <<0>>}
  # Independent Python liblzma (FORMAT_RAW with 4 KiB dictionary) and checks
  # extracted from its corresponding FORMAT_XZ blocks.
  @raw <<1, 0, 8, "123456789", 0>>
  @checks [
    {:crc32, Base.decode16!("2639F4CB")},
    {:crc64, Base.decode16!("FA3919DFBBC95D99")},
    {:sha256, Base.decode16!("15E2B0D3C33891EBB0F1EF609EC419420C20E320CE94C65FBC8C3312448EB225")}
  ]
  @compressed Base.decode16!(
                "E00513001B5D00241949986F1019C6D731EB36D842BCE1312A65396E6BDB2EC9320000"
              )
  @delta Base.decode16!(
           "E063FF003F5D0000009522BF8C2EBC50A133874BD40214B5F191E6226B48C95676B04678D6B8F7D4FA843BA02C70B9B1F57E67BE0E91492494F6A63A29C044A78FB00F578C0000"
         )
  @delta_chain Base.decode16!(
                 "E063FF00455D00000091884B94E8E559F82990D1890F42AFB213FF297E21B222A10C98CBD4175654B6F26FE4B783B60E519980055A347CD7F979D513B434A491CD6321344774DC9513CF180000"
               )

  test "independent raw block verifies all three checks with on-disk byte order" do
    for {kind, check} <- @checks do
      expected = %{
        verification: :verified,
        check_valid: true,
        check_computed: Base.encode16(check, case: :lower),
        decoded_size_valid: true
      }

      assert XZVerify.verify(@raw, 9, [@lzma2], kind, check) == expected
    end

    # Check ID aliases are the XZ on-disk IDs.
    for {{_, check}, id} <- Enum.zip(@checks, [1, 4, 10]) do
      assert %{verification: :verified} = XZVerify.verify(@raw, 9, [@lzma2], id, check)
    end
  end

  test "compressed LZMA2 block verifies and a wrong CRC is distinguished from payload failure" do
    check = Base.decode16!("657EC583F568A47A")

    assert %{verification: :verified, decoded_size_valid: true} =
             XZVerify.verify(@compressed, 1300, [@lzma2], :crc64, check)

    assert %{
             verification: :check_mismatch,
             check_valid: false,
             check_computed: "657ec583f568a47a",
             decoded_size_valid: true
           } = XZVerify.verify(@compressed, 1300, [@lzma2], :crc64, <<0::64>>)
  end

  test "independent Delta and multi-Delta streams verify after inverse filter chain" do
    # Uncompressed data = bytes 0..255 repeated 100 times.
    checks = [
      {1, Base.decode16!("3B4D0F13")},
      {4, Base.decode16!("D9550DDDCFE51093")},
      {10, Base.decode16!("22C27B021752596140145A93194D9CDF33B0B1B454F50FD1B430491EB3EB3CB9")}
    ]

    for {kind, check} <- checks do
      assert %{verification: :verified} =
               XZVerify.verify(@delta, 25_600, [%{id: 3, properties: <<0>>}, @lzma2], kind, check)

      filters = [
        %{id: 3, properties: <<0>>},
        %{id: 3, properties: <<6>>},
        %{id: 3, properties: <<255>>},
        @lzma2
      ]

      assert %{verification: :verified} =
               XZVerify.verify(@delta_chain, 25_600, filters, kind, check)
    end
  end

  test "no check still validates the complete decoded size" do
    assert %{
             verification: :no_check,
             check_valid: nil,
             check_computed: nil,
             decoded_size_valid: true
           } = XZVerify.verify(@raw, 9, [@lzma2], 0, <<>>)

    assert %{verification: :invalid_or_unsupported_data, decoded_size_valid: nil} =
             XZVerify.verify(@raw, 10, [@lzma2], :none, <<>>)

    assert %{verification: :verified, check_computed: "0000000000000000"} =
             XZVerify.verify(<<0>>, 0, [@lzma2], :crc64, <<0::64>>)
  end

  test "unknown check IDs and unsupported BCJ filters remain opaque" do
    assert %{verification: :unsupported_check, decoded_size_valid: nil, check_valid: nil} =
             XZVerify.verify(@raw, 9, [@lzma2], 2, <<0::32>>)

    assert %{verification: :unsupported_filter, decoded_size_valid: nil, check_valid: nil} =
             XZVerify.verify(@raw, 9, [%{id: 4, properties: <<>>}, @lzma2], :crc32, <<0::32>>)
  end

  test "malformed filter properties and check widths are rejected without decoder execution" do
    assert %{verification: :invalid_check, check_valid: nil} =
             XZVerify.verify(@raw, 9, [@lzma2], :crc32, <<0>>)

    for filters <- [
          [],
          [%{id: 0x21, properties: <<41>>}],
          [%{id: 3, properties: <<>>}, @lzma2],
          [@lzma2, %{id: 3, properties: <<0>>}],
          List.duplicate(%{id: 3, properties: <<0>>}, 4) ++ [@lzma2]
        ] do
      assert %{verification: :invalid_filter, check_valid: nil} =
               XZVerify.verify(@raw, 9, filters, :none, <<>>)
    end
  end

  test "all truncated prefixes, extra packed bytes and wrong declared output lengths fail" do
    for n <- 0..(byte_size(@compressed) - 1) do
      assert %{verification: :invalid_or_unsupported_data, decoded_size_valid: nil} =
               XZVerify.verify(binary_part(@compressed, 0, n), 1300, [@lzma2], :none, <<>>)
    end

    assert %{verification: :invalid_or_unsupported_data} =
             XZVerify.verify(@compressed <> <<0>>, 1300, [@lzma2], :none, <<>>)

    assert %{verification: :invalid_or_unsupported_data} =
             XZVerify.verify(@compressed, 1299, [@lzma2], :none, <<>>)
  end

  test "output and compressed-input verification budgets are hard ceilings" do
    assert %{verification: :verification_limit, check_valid: nil} =
             XZVerify.verify(@compressed, 524_289, [@lzma2], :none, <<>>)

    assert %{verification: :verification_limit, check_valid: nil} =
             XZVerify.verify(:binary.copy(<<0>>, 2_097_153), 0, [@lzma2], :none, <<>>)
  end
end
