defmodule FormatParser.ZstdVerifyTest do
  use ExUnit.Case, async: true

  alias FormatParser.Archive.ZstdVerify

  @magic <<0xFD2FB528::little-32>>
  # Reference OTP 28's bundled Zstandard compressor, with content checksums.
  @raw Base.decode16!("28B52FFD240529000068656C6C6FA36D9F88")
  @compressed Base.decode16!("28B52FFD6430745D00001861626301002AB5BB1B02F589AF48")
  @unknown Base.decode16!("28B52FFD04285D00001861626301002AB5BB1B02F589AF48")

  defp frame(window, size, checksum, type, block_size, stored),
    do: %{
      window_size: window,
      content_size: size,
      dictionary_id: nil,
      checksum: checksum,
      blocks: [%{type: type, size: block_size, stored_size: stored}]
    }

  defp native?, do: Code.ensure_loaded?(:zstd)

  test "raw native frame verifies known checksum and returns a seekable content hash only" do
    metadata = frame(5, 5, 0x889F6DA3, :raw, 5, 5)

    if native?() do
      assert {%{
                verification: :verified,
                uncompressed_size: 5,
                checksum_verified: true,
                content_hash32: 0x889F6DA3
              }, 5} =
               ZstdVerify.verify(@raw, metadata, 5)
    else
      assert {%{verification: :unsupported}, 0} = ZstdVerify.verify(@raw, metadata, 5)
    end
  end

  test "independent compressed frame, multiple XXH64 stripes and unknown declared size" do
    if native?() do
      assert {%{
                verification: :verified,
                uncompressed_size: 30_000,
                checksum_verified: true,
                content_hash32: 0x48AF89F5
              }, 30_000} =
               ZstdVerify.verify(
                 @compressed,
                 frame(30_000, 30_000, 0x48AF89F5, :compressed, 11, 11),
                 30_000
               )

      assert {%{verification: :verified, uncompressed_size: 30_000, checksum_verified: true},
              30_000} =
               ZstdVerify.verify(
                 @unknown,
                 frame(32_768, nil, 0x48AF89F5, :compressed, 11, 11),
                 32_768
               )
    end
  end

  test "raw, RLE, empty, missing checksum and signed 64-bit arithmetic" do
    if native?() do
      rle = @magic <> <<32, 99, 99 * 8 + 3::little-24, ?a>>

      assert {%{
                verification: :verified,
                content_hash32: 0xC4D0BA42,
                checksum_verified: nil,
                uncompressed_size: 99
              }, 99} =
               ZstdVerify.verify(rle, frame(99, 99, nil, :rle, 99, 1), 99)

      empty = @magic <> <<32, 0, 1::little-24>>

      assert {%{verification: :verified, content_hash32: 0x51D8E999, uncompressed_size: 0}, 0} =
               ZstdVerify.verify(empty, frame(0, 0, nil, :raw, 0, 0), 0)
    end
  end

  test "dictionary, window, input and declared output bounds reject before native decoding" do
    metadata = frame(5, 5, 0x889F6DA3, :raw, 5, 5)

    assert {%{verification: :dictionary_required}, 0} =
             ZstdVerify.verify(@raw, %{metadata | dictionary_id: 17}, 10)

    assert {%{verification: :limit}, 0} =
             ZstdVerify.verify(@raw, %{metadata | window_size: 8_388_609}, 10)

    assert {%{verification: :limit}, 0} = ZstdVerify.verify(@raw, metadata, 4)

    assert {%{verification: :limit}, 0} =
             ZstdVerify.verify(:binary.copy(<<0>>, 8_388_609), metadata, 10)
  end

  test "conservative compressed block bound can exceed small actual output" do
    if native?() do
      metadata = frame(32_768, nil, 0x48AF89F5, :compressed, 11, 11)
      assert {%{verification: :limit}, 0} = ZstdVerify.verify(@unknown, metadata, 31_000)
    end
  end

  test "header, exact single-frame extent, and block descriptors must match; no guessed output" do
    if native?() do
      metadata = frame(5, 5, 0x889F6DA3, :raw, 5, 5)

      for {bytes, descriptor} <- [
            {@raw <> @raw, metadata},
            {binary_part(@raw, 0, byte_size(@raw) - 1), metadata},
            {@raw, %{metadata | window_size: 6}},
            {@raw, %{metadata | content_size: 6}},
            {@raw, %{metadata | checksum: 0}},
            {@raw, %{metadata | blocks: [%{type: :compressed, size: 5, stored_size: 5}]}},
            {@raw, %{metadata | blocks: []}}
          ] do
        assert {%{verification: :invalid, content_hash32: nil, uncompressed_size: nil}, 0} =
                 ZstdVerify.verify(bytes, descriptor, 10)
      end

      # FCS 10 but only 5 raw output bytes. Native is not called with that claim.
      malformed = @magic <> <<32, 10, 41::little-24, "hello">>

      assert {%{verification: :invalid}, 0} =
               ZstdVerify.verify(malformed, frame(10, 10, nil, :raw, 5, 5), 10)
    end
  end

  test "native error charges structural verification budget even if output is discarded" do
    if native?() do
      corrupt = binary_part(@raw, 0, byte_size(@raw) - 4) <> <<0::32>>

      assert {%{verification: :invalid, uncompressed_size: nil, content_hash32: nil}, 5} =
               ZstdVerify.verify(corrupt, frame(5, 5, 0, :raw, 5, 5), 10)
    end
  end

  test "independent native reference checksum covers every XXH64 tail length" do
    if native?() do
      for size <- 1..96 do
        bytes = :binary.list_to_bin(for i <- 1..size, do: rem(i * 19, 256))
        native = native_call(:compress, [bytes, %{checksumFlag: true}]) |> IO.iodata_to_binary()
        <<checksum::little-32>> = binary_part(native, byte_size(native) - 4, 4)
        raw = @magic <> <<32, size, size * 8 + 1::little-24, bytes::binary>>

        assert {%{verification: :verified, checksum_verified: nil, content_hash32: ^checksum},
                ^size} =
                 ZstdVerify.verify(raw, frame(size, size, nil, :raw, size, size), size)
      end
    end
  end

  defp native_call(function, arguments), do: apply(:zstd, function, arguments)
end
