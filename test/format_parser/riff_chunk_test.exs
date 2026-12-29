defmodule FormatParser.RIFFChunkTest do
  use ExUnit.Case, async: true
  alias FormatParser.Audio.WAVChunks
  alias FormatParser.RIFFChunk

  test "zero and even sizes do not consume a pad byte" do
    assert RIFFChunk.extent(<<9, 8>>, 0) == {<<>>, <<9, 8>>, nil, :complete}
    assert RIFFChunk.extent(<<1, 2, 9>>, 2) == {<<1, 2>>, <<9>>, nil, :complete}
  end

  test "odd size consumes exactly one pad byte and returns its unchanged value" do
    assert RIFFChunk.extent(<<1, 2, 3, 0, 9>>, 3) == {<<1, 2, 3>>, <<9>>, 0, :complete}
    assert RIFFChunk.extent(<<1, 2, 3, 17, 9>>, 3) == {<<1, 2, 3>>, <<9>>, 17, :complete}
  end

  test "missing pad differs from a truncated payload, including huge resolved RF64 lengths" do
    assert RIFFChunk.extent(<<1, 2, 3>>, 3) == {<<1, 2, 3>>, <<>>, nil, :missing_chunk_padding}
    assert RIFFChunk.extent(<<1, 2>>, 3) == {<<1, 2>>, <<>>, nil, :truncated_chunk}

    assert RIFFChunk.extent(<<1, 2>>, 0xFFFFFFFFFFFFFFFF) ==
             {<<1, 2>>, <<>>, nil, :truncated_chunk}
  end

  test "common descriptor keeps payload completeness separate from pad availability" do
    expected = %{
      id: "TEST",
      offset: 100,
      data_offset: 108,
      size: 3,
      available_size: 3,
      complete: true,
      payload: <<1, 2, 3>>
    }

    assert RIFFChunk.describe("TEST", 3, 100, <<1, 2, 3, 0, 7>>) ==
             {expected, <<7>>, 0, :complete}

    assert RIFFChunk.describe("TEST", 3, 100, <<1, 2, 3>>) ==
             {expected, <<>>, nil, :missing_chunk_padding}

    assert RIFFChunk.describe("TEST", 3, 100, <<1, 2>>) ==
             {%{expected | complete: false, available_size: 2, payload: <<1, 2>>}, <<>>, nil,
              :truncated_chunk}
  end

  test "little- and big-endian WAVE list readers retain explicit sizes and absolute offsets" do
    little = <<"JUNK", 3::little-32, 1, 2, 3, 17, "TEST", 0::little-32>>
    big = <<"JUNK", 3::32, 1, 2, 3, 17, "TEST", 0::32>>

    for {bytes, endian} <- [{little, :little}, {big, :big}] do
      assert {[
                %{
                  id: "JUNK",
                  offset: 50,
                  data_offset: 58,
                  declared_size: 3,
                  size: 3,
                  complete: true,
                  payload: <<1, 2, 3>>
                },
                %{
                  id: "TEST",
                  offset: 62,
                  data_offset: 70,
                  declared_size: 0,
                  size: 0,
                  complete: true,
                  payload: <<>>
                }
              ], []} = WAVChunks.list(bytes, 50, endian)
    end
  end

  test "public WebP warns about nonzero padding without treating it as payload" do
    file =
      <<"RIFF", 24::little-32, "WEBP", "TEST", 3::little-32, 1, 2, 3, 17, "NEXT", 0::little-32>>

    assert %FormatParser.Image{format: :webp, intrinsics: info} = FormatParser.parse(file)

    assert [
             %{type: "TEST", data: <<1, 2, 3>>, padding: 17, offset: 12},
             %{type: "NEXT", offset: 24, length: 0}
           ] = info.chunks

    assert {:nonzero_padding, 12} in info.warnings
  end
end
