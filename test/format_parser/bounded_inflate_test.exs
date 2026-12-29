defmodule FormatParser.BoundedInflateTest do
  use ExUnit.Case, async: true
  alias FormatParser.BoundedInflate
  alias FormatParser.Document.PDFStream

  # Independently produced with Python zlib.compress, gzip.compress(mtime=0),
  # and zlib.compressobj(wbits=-15), from the exact 16 bytes below.
  @plain <<"bounded stream", 0, 0xFF>>
  @zlib Base.decode16!("789C4BCA2FCD4B494D51282E294A4DCC65F80F0035EF068D")
  @gzip Base.decode16!("1F8B08000000000002FF4BCA2FCD4B494D51282E294A4DCC65F80F008934484D10000000")
  @raw Base.decode16!("4BCA2FCD4B494D51282E294A4DCC65F80F00")
  @large Base.decode16!(
           "789CEDC2411100000803A085D3AFFDDBCC221CA401000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000080EECD0310368849"
         )
  @dictionary Base.decode16!("78BB16C004374B81B314104C005D33088D")
  @streams [{:zlib, @zlib}, {:gzip, @gzip}, {:raw, @raw}]

  test "independent wrapper vectors decode exact bytes, without conflating wrappers" do
    for {wrapper, bytes} <- @streams do
      assert BoundedInflate.inflate(bytes, wrapper, 16) == {:ok, @plain}
      assert BoundedInflate.inflate(bytes, wrapper, 17) == {:ok, @plain}
      assert BoundedInflate.inflate(bytes, wrapper, 15) == {:error, :output_limit}
    end

    assert BoundedInflate.inflate(@gzip, :zlib, 20) == {:error, :invalid_stream}
    assert BoundedInflate.inflate(@zlib, :gzip, 20) == {:error, :invalid_stream}
  end

  test "cumulative output cap includes all batches and checks before finishing" do
    # Independently generated Python zlib vector: 32,768 pairs of NUL/FF, then END.
    expected = :binary.copy(<<0, 0xFF>>, 32_768) <> "END"
    assert BoundedInflate.inflate(@large, :zlib, 65_539) == {:ok, expected}
    assert BoundedInflate.inflate(@large, :zlib, 65_538) == {:error, :output_limit}
    assert BoundedInflate.inflate(@large, :zlib, 0) == {:error, :output_limit}
  end

  test "truncated prefixes, checksum corruption and missing dictionary fail safely" do
    for {wrapper, bytes} <- @streams, size <- 0..(byte_size(bytes) - 1) do
      assert BoundedInflate.inflate(binary_part(bytes, 0, size), wrapper, 20) ==
               {:error, :invalid_stream}
    end

    corrupted = binary_part(@zlib, 0, byte_size(@zlib) - 1) <> <<0>>
    assert BoundedInflate.inflate(corrupted, :zlib, 20) == {:error, :invalid_stream}
    assert BoundedInflate.inflate(@dictionary, :zlib, 100) == {:error, :invalid_stream}

    # A subsequent independent call is not affected by failed inflater state.
    assert BoundedInflate.inflate(@zlib, :zlib, 16) == {:ok, @plain}
  end

  test "empty stream succeeds at zero output limit while absent input fails" do
    # Python zlib.compress(b'') and raw empty Deflate stream.
    assert BoundedInflate.inflate(<<0x78, 0x9C, 3, 0, 0, 0, 0, 1>>, :zlib, 0) == {:ok, <<>>}
    assert BoundedInflate.inflate(<<3, 0>>, :raw, 0) == {:ok, <<>>}
    assert BoundedInflate.inflate(<<>>, :zlib, 0) == {:error, :invalid_stream}
  end

  test "PDF FlateDecode maps invalid streams and cumulative cap to its existing diagnostics" do
    decode = fn bytes ->
      PDFStream.decode(
        bytes <> "\nendstream",
        %{value: %{"Filter" => {:name, "FlateDecode"}}, stream_offset: 0},
        byte_size(bytes)
      )
    end

    assert decode.(@zlib) == {:ok, @plain}
    assert decode.(@gzip) == {:error, :invalid_flate_stream}
    assert decode.(@dictionary) == {:error, :invalid_flate_stream}

    assert decode.(:zlib.compress(:binary.copy(<<0>>, 8_388_609))) ==
             {:error, :decoded_stream_limit}
  end
end
