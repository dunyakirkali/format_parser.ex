defmodule FormatParser.ISOBMFFBoxTest do
  use ExUnit.Case, async: true
  alias FormatParser.ISOBMFFBox

  @user_type <<0x0123456789ABCDEF0123456789ABCDEF::128>>

  test "32-bit size includes its eight-byte header and preserves following bytes" do
    # ISO BMFF box header: size (32 bits), type (32 bits), payload.
    assert ISOBMFFBox.read(<<11::32, "free", 1, 2, 3, 0xFE, 0xFF>>, 17, :user_type) ==
             {:ok,
              %{
                type: "free",
                size: 11,
                size_field: 11,
                offset: 17,
                header_size: 8,
                data_offset: 25,
                data_length: 3,
                uuid: nil,
                data: <<1, 2, 3>>
              }, <<0xFE, 0xFF>>}
  end

  test "extended size uses a sixteen-byte header and zero size consumes enclosing extent" do
    assert {:ok,
            %{
              size: 18,
              size_field: 1,
              header_size: 16,
              data_offset: 26,
              data_length: 2,
              data: <<4, 5>>
            }, <<6>>} =
             ISOBMFFBox.read(<<1::32, "free", 18::64, 4, 5, 6>>, 10, :user_type)

    assert {:ok,
            %{
              size: 11,
              size_field: 0,
              header_size: 8,
              data_offset: 18,
              data_length: 3,
              data: <<4, 5, 6>>
            }, <<>>} =
             ISOBMFFBox.read(<<0::32, "free", 4, 5, 6>>, 10, :user_type)
  end

  test "UUID user type extends the header, including for large and to-end sizes" do
    for {bytes, size_field, total, header, rest} <- [
          {<<26::32, "uuid", @user_type::binary, 1, 2, 3>>, 26, 26, 24, <<3>>},
          {<<1::32, "uuid", 34::64, @user_type::binary, 1, 2, 3>>, 1, 34, 32, <<3>>},
          {<<0::32, "uuid", @user_type::binary, 1, 2>>, 0, 26, 24, <<>>}
        ] do
      assert {:ok,
              %{
                type: "uuid",
                size: ^total,
                size_field: ^size_field,
                header_size: ^header,
                uuid: @user_type,
                data_length: 2,
                data: <<1, 2>>
              }, ^rest} =
               ISOBMFFBox.read(bytes, 0, :user_type)
    end
  end

  test "opaque UUID policy preserves the existing JPEG XL interpretation" do
    assert {:ok,
            %{
              type: "uuid",
              size: 26,
              header_size: 8,
              uuid: nil,
              data_length: 18,
              data: <<@user_type::binary, 1, 2>>
            }, <<3>>} =
             ISOBMFFBox.read(<<26::32, "uuid", @user_type::binary, 1, 2, 3>>, 0, :opaque)

    assert {:ok, %{header_size: 8, data: <<>>}, <<>>} =
             ISOBMFFBox.read(<<8::32, "uuid">>, 0, :opaque)

    assert {:error, :invalid_box_size} = ISOBMFFBox.read(<<8::32, "uuid">>, 0, :user_type)
  end

  test "malformed lengths and incomplete headers have distinct diagnostics" do
    valid = <<12::32, "free", 1, 2, 3, 4>>

    for size <- 0..7, mode <- [:user_type, :opaque] do
      assert {:error, :truncated_box_header} =
               ISOBMFFBox.read(binary_part(valid, 0, size), 0, mode)
    end

    for bytes <- [
          <<7::32, "free">>,
          <<12::32, "free">>,
          <<1::32, "free">>,
          <<1::32, "free", 15::64>>,
          <<1::32, "free", 0xFFFFFFFFFFFFFFFF::64>>
        ],
        mode <- [:user_type, :opaque] do
      assert {:error, :invalid_box_size} = ISOBMFFBox.read(bytes, 0, mode)
    end

    assert {:error, :invalid_box_size} =
             ISOBMFFBox.read(<<16::32, "uuid", @user_type::binary>>, 0, :user_type)
  end

  test "public JPEG XL inventory keeps opaque UUID bytes without ISO-only fields" do
    raw = File.read!("priv/test-generated.jxl")

    file =
      <<12::32, "JXL ", 13, 10, 135, 10, 20::32, "ftyp", "jxl ", 0::32, "jxl ", 26::32, "uuid",
        @user_type::binary, 1, 2, 8 + byte_size(raw)::32, "jxlc", raw::binary>>

    assert %FormatParser.Image{format: :jxl, width_px: 96, intrinsics: info} =
             FormatParser.parse(file)

    assert [_, _, uuid, _] = info.boxes

    assert uuid == %{
             type: "uuid",
             size: 26,
             offset: 32,
             header_size: 8,
             data_offset: 40,
             data_length: 18
           }

    assert [%{type: "uuid", offset: 32, byte_count: 18, raw: <<@user_type::binary, 1, 2>>}] =
             info.metadata_boxes
  end
end
