defmodule FormatParser.OpaqueMetadataTest do
  use ExUnit.Case, async: true
  alias FormatParser.Metadata.Opaque

  test "raw descriptor records actual byte size and completeness at the 64 KiB boundary" do
    prefix = :binary.copy(<<0xFE, 0xAB>>, 32_768)
    below = :binary.copy(<<7>>, 65_535)

    assert Opaque.raw(below, 65_536) == %{data: below, data_size: 65_535, data_complete: true}

    assert Opaque.raw(prefix, 65_536) == %{data: prefix, data_size: 65_536, data_complete: true}

    assert Opaque.raw(prefix <> <<0xCD>>, 65_536) == %{
             data: prefix,
             data_size: 65_537,
             data_complete: false
           }
  end

  test "prefix descriptor retains exactly four KiB or the supplied limit and no extra keys" do
    prefix = :binary.copy(<<0xAB, 0xCD>>, 2048)
    below = :binary.copy(<<9>>, 4095)
    assert Opaque.prefix(below) == %{size: 4095, prefix: below}
    assert Opaque.prefix(prefix) == %{size: 4096, prefix: prefix}
    assert Opaque.prefix(prefix <> <<0xEF>>) == %{size: 4097, prefix: prefix}
    short = :binary.copy(<<42>>, 256)
    assert Opaque.prefix(short <> <<0xAB>>, 256) == %{size: 257, prefix: short}
  end

  test "empty inputs and zero allowance retain no bytes" do
    assert Opaque.raw(<<>>, 0) == %{data: <<>>, data_size: 0, data_complete: true}
    assert Opaque.raw(<<1>>, 0) == %{data: <<>>, data_size: 1, data_complete: false}
    assert Opaque.prefix(<<>>) == %{size: 0, prefix: <<>>}
    assert Opaque.prefix(<<1>>, 0) == %{size: 1, prefix: <<>>}
  end

  test "copied metadata does not retain a large enclosing binary" do
    backing = :binary.copy(<<1, 2>>, 524_288)
    slice = binary_part(backing, 10, 8192)
    expected = :binary.copy(<<1, 2>>, 2048)
    assert :binary.referenced_byte_size(slice) == 1_048_576
    raw = Opaque.raw(slice, 4096)
    prefix = Opaque.prefix(slice)
    assert raw.data == expected and prefix.prefix == expected
    assert :binary.referenced_byte_size(raw.data) == 4096
    assert :binary.referenced_byte_size(prefix.prefix) == 4096
  end

  test "public FLAC unknown block keeps the independently bounded raw descriptor" do
    prefix = :binary.copy(<<0xCD>>, 65_536)
    data = prefix <> <<0xEF>>

    streaminfo =
      <<1024::16, 4096::16, 0::24, 8192::24, 48_000::20, 1::3, 23::5, 96_000::36, 0::128>>

    file =
      <<"fLaC", 0::1, 0::7, 34::24, streaminfo::binary, 1::1, 7::7, 65_537::24, data::binary>>

    assert %FormatParser.Audio{format: :flac, intrinsics: info} = FormatParser.parse(file)
    assert [_, %{type: 7, value: value}] = info.metadata_blocks
    assert value == %{data: prefix, data_size: 65_537, data_complete: false}
  end

  test "public FLV header extension preserves its distinct 256-byte cap" do
    prefix = :binary.copy(<<0xCD>>, 256)
    file = <<"FLV", 1, 5, 266::32, prefix::binary, 0xEF, 0::32>>

    assert %FormatParser.Video{format: :flv, intrinsics: info} = FormatParser.parse(file)
    assert info.header.extension == %{size: 257, prefix: prefix}
  end
end
