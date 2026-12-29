defmodule FormatParser.PNGPropertyTest do
  use ExUnit.Case, async: true
  @signature <<137, 80, 78, 71, 13, 10, 26, 10>>

  defp chunk(type, data) do
    body = type <> data
    <<byte_size(data)::32, body::binary, :erlang.crc32(body)::32>>
  end

  test "generated scanlines round trip and damaged envelopes retain only trustworthy dimensions" do
    :rand.seed(:exsss, {42, 216, 220})

    for {color, channels} <- [{0, 1}, {2, 3}, {4, 2}, {6, 4}], depth <- [8, 16], _ <- 1..8 do
      w = :rand.uniform(80)
      h = :rand.uniform(48)
      row = :rand.bytes(w * channels * div(depth, 8))
      pixels = :zlib.compress(:binary.copy(<<0, row::binary>>, h))
      prefix = @signature <> chunk("IHDR", <<w::32, h::32, depth, color, 0, 0, 0>>)
      tail = chunk("IDAT", pixels) <> chunk("IEND", "")
      file = prefix <> tail

      assert %FormatParser.Image{format: :png, width_px: ^w, height_px: ^h, intrinsics: m} =
               FormatParser.parse(file)

      assert {m.color_type, m.bit_depth, m.image_data_bytes, m.warnings} ==
               {color, depth, byte_size(pixels), []}

      for cut <- [8, 32, 33, 33 + :rand.uniform(byte_size(tail) - 1), byte_size(file) - 1] do
        result = FormatParser.parse(binary_part(file, 0, cut))

        if cut < 33 do
          assert result == {:error, "Unknown"}
        else
          assert %FormatParser.Image{width_px: ^w, height_px: ^h} = result
          assert :missing_or_invalid_iend in result.intrinsics.warnings
        end
      end

      <<_::32, body::binary>> = tail

      for length <- [byte_size(pixels) - 1, byte_size(pixels) + 1, 0x7FFFFFFF, 0xFFFFFFFF] do
        result = FormatParser.parse(prefix <> <<length::32, body::binary>>)
        assert :missing_idat in result.intrinsics.warnings
      end

      if color == 0 and depth == 8 do
        bomb = :zlib.compress(:binary.copy("x", 16 * 1024 * 1024 + :rand.uniform(65_536)))
        text = chunk("zTXt", <<"Note", 0, 0, bomb::binary>>)
        m = FormatParser.parse(prefix <> text <> tail).intrinsics
        assert {:metadata_limit_reached, "zTXt"} in m.warnings
        refute Map.has_key?(m, :text)
        assert m.image_data_bytes == byte_size(pixels)
      end
    end
  end
end
