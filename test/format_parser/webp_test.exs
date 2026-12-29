defmodule FormatParser.WebPTest do
  use ExUnit.Case, async: true
  import Bitwise

  defp chunk(type, data) do
    padding = if rem(byte_size(data), 2) == 1, do: <<0>>, else: <<>>
    <<type::binary-size(4), byte_size(data)::little-32, data::binary, padding::binary>>
  end

  defp riff(chunks) do
    body = IO.iodata_to_binary(chunks)
    <<"RIFF", byte_size(body) + 4::little-32, "WEBP", body::binary>>
  end

  defp vp8(w, h, tag \\ 0x10),
    do: <<tag::little-24, 0x9D, 1, 0x2A, w::little-16, h::little-16>>

  defp vp8l(w, h, alpha \\ 0, version \\ 0) do
    bits = w - 1 ||| (h - 1) <<< 14 ||| alpha <<< 28 ||| version <<< 29
    <<0x2F, bits::little-32>>
  end

  defp vp8x(w, h, flags),
    do: <<flags, 0::24, w - 1::little-24, h - 1::little-24>>

  defp frame(x, y, w, h, duration, flags, chunks) do
    data = IO.iodata_to_binary(chunks)

    chunk(
      "ANMF",
      <<x::little-24, y::little-24, w - 1::little-24, h - 1::little-24, duration::little-24,
        flags, data::binary>>
    )
  end

  defp profile do
    <<132::32, 0::32, 0x04300000::32, "mntr", "RGB ", "XYZ ", 2026::16, 12::16, 26::16, 12::16,
      0::16, 0::16, "acsp", 0::92*8>>
  end

  test "real lossy fixture dimensions match independent image inspection" do
    result = "priv/test.webp" |> File.read!() |> FormatParser.parse()
    assert {result.format, result.width_px, result.height_px} == {:webp, 320, 214}
    assert result.intrinsics.encoding == :lossy
    assert result.intrinsics.scan_complete
    assert result.intrinsics.warnings == []

    assert [%{type: "VP8 ", offset: 12, length: 10_454, decoded: header}] =
             result.intrinsics.chunks

    assert header.key_frame
    assert header.show_frame
    assert header.version == 1
    assert header.first_partition_size == 1436
  end

  test "VP8 key-frame scaling and lossless packed dimensions, alpha hint and version" do
    result =
      riff([chunk("VP8 ", vp8(0x8000 ||| 100, 0x4000 ||| 50, 0x14))]) |> FormatParser.parse()

    assert {result.width_px, result.height_px} == {100, 50}

    assert [%{decoded: %{horizontal_scale: 2, vertical_scale: 1, version: 2}}] =
             result.intrinsics.chunks

    result = riff([chunk("VP8L", vp8l(16_384, 321, 1))]) |> FormatParser.parse()
    assert {result.width_px, result.height_px} == {16_384, 321}
    assert result.intrinsics.encoding == :lossless
    assert result.intrinsics.has_alpha
    assert [%{decoded: %{alpha_hint: true, version: 0}}] = result.intrinsics.chunks

    result = riff([chunk("VP8L", vp8l(1, 1, 0, 1))]) |> FormatParser.parse()
    assert {:nonzero_reserved_bits, 12} in result.intrinsics.warnings
  end

  test "extended still image retains profiles, alpha header and unknown odd chunks" do
    exif =
      <<"II", 42::little-16, 8::little-32, 1::little-16, 274::little-16, 3::little-16,
        1::little-32, 6::little-16, 0::16, 0::little-32>>

    xmp = "<xmp>metadata</xmp>"
    icc = profile()

    file =
      riff([
        chunk("VP8X", vp8x(30, 20, 0x3C)),
        chunk("ICCP", icc),
        chunk("ALPH", <<0::2, 1::2, 3::2, 1::2, 5, 6>>),
        chunk("VP8 ", vp8(30, 20)),
        chunk("EXIF", <<"Exif", 0, 0, exif::binary>>),
        chunk("XMP ", xmp),
        chunk("zzzz", <<1, 2, 3>>)
      ])

    result = FormatParser.parse(file)
    meta = result.intrinsics
    assert {result.width_px, result.height_px} == {30, 20}
    assert meta.canvas.icc_profile and meta.canvas.exif and meta.canvas.xmp and meta.canvas.alpha
    assert meta.has_alpha
    refute meta.animated
    assert [%{data: ^icc, decoded: {:ok, %{color_space: "RGB "}}}] = meta.icc_profiles

    assert [%{decoded: {:ok, %{directories: [%{entries: [%{name: :orientation, value: 6}]}]}}}] =
             meta.exif

    assert [%{data: ^xmp, decoded: ^xmp}] = meta.xmp

    assert %{decoded: %{preprocessing: 1, filter: 3, compression: 1, data_bytes: 2}} =
             Enum.find(meta.chunks, &(&1.type == "ALPH"))

    assert %{type: "zzzz", data: <<1, 2, 3>>, padding: 0, length: 3} = List.last(meta.chunks)
    assert meta.warnings == []
  end

  test "mixed animation frames retain offsets, precise durations, alpha, blending and disposal" do
    file =
      riff([
        chunk("VP8X", vp8x(100, 200, 0x12)),
        chunk("ANIM", <<10, 20, 30, 40, 0::little-16>>),
        frame(2, 3, 10, 20, 123, 0, [chunk("VP8L", vp8l(10, 20, 1)), chunk("abcd", <<1>>)]),
        frame(4, 5, 30, 40, 456, 3, [chunk("ALPH", <<0, 1>>), chunk("VP8 ", vp8(30, 40))])
      ])

    result = FormatParser.parse(file)
    meta = result.intrinsics
    assert {result.width_px, result.height_px} == {100, 200}
    assert meta.encoding == :mixed and meta.animated and meta.has_alpha
    assert meta.animation.background_color == %{red: 30, green: 20, blue: 10, alpha: 40}
    assert meta.animation.infinite_loop and meta.animation.loop_count == 0
    assert meta.duration_ms == 579 and meta.frame_count == 2

    assert [first, second] = meta.frames
    assert {first.x_offset, first.y_offset, first.width, first.height} == {4, 6, 10, 20}
    assert {first.blend, first.dispose, first.duration_ms} == {:alpha_blend, :none, 123}

    assert {second.x_offset, second.y_offset, second.blend, second.dispose} ==
             {8, 10, :replace, :background}

    assert first.encoding == :lossless and second.encoding == :lossy
    assert first.has_alpha and second.has_alpha
    parent = Enum.find(meta.chunks, &(&1.type == "ANMF"))
    # RIFF header 12 + VP8X 18 + ANIM 14 + ANMF header 8 + frame header 16.
    assert parent.offset == 44
    assert parent.data_offset == 52
    assert hd(first.chunks).offset == 68
    assert %{data: <<1>>, type: "abcd"} = List.last(first.chunks)
    assert meta.warnings == []
  end

  test "bounds RIFF sizes, child data, padding, trailing bytes and truncated files" do
    file = riff([chunk("VP8L", vp8l(8, 9))])
    result = FormatParser.parse(file <> chunk("XMP ", "not in RIFF"))
    assert result.intrinsics.trailing_bytes > 0
    assert result.intrinsics.xmp == []
    assert :trailing_data in result.intrinsics.warnings

    for size <- 12..(byte_size(file) - 1) do
      result = FormatParser.parse(binary_part(file, 0, size))
      refute result.intrinsics.scan_complete
      assert :truncated_riff in result.intrinsics.warnings
    end

    result = FormatParser.parse(riff([<<"TEST", 100::little-32, 1, 2>>]))
    assert [%{type: "TEST", truncated: true, available_length: 2}] = result.intrinsics.chunks
    refute result.intrinsics.scan_complete

    result = FormatParser.parse(riff([<<"TEST", 1::little-32, 1, 255>>]))
    assert {:nonzero_padding, 12} in result.intrinsics.warnings

    result = FormatParser.parse(riff([<<"TEST", 1::little-32, 1>>]))
    assert {:missing_padding, 12} in result.intrinsics.warnings
    refute result.intrinsics.scan_complete

    result = FormatParser.parse(<<"RIFF", 2::little-32, "WEBP">>)
    assert :invalid_riff_size in result.intrinsics.warnings
    refute result.intrinsics.scan_complete
  end

  test "invalid frame headers, dimensions and nested ANMF are diagnostic, not recursive" do
    nested = frame(0, 0, 1, 1, 1, 0, [])

    result =
      riff([
        chunk("VP8X", vp8x(10, 10, 0x02)),
        chunk("ANIM", <<0, 0, 0, 255, 2::little-16>>),
        frame(10, 0, 5, 5, 1, 0, [chunk("VP8L", vp8l(1, 1)), nested]),
        chunk("ANMF", <<1, 2>>)
      ])
      |> FormatParser.parse()

    meta = result.intrinsics
    assert meta.animation.loop_count == 2
    refute meta.animation.infinite_loop
    assert meta.frame_count == 1
    assert Enum.any?(meta.warnings, &match?({:frame_outside_canvas, 20, 0}, &1))
    assert Enum.any?(meta.warnings, &match?({:frame_dimension_mismatch, _}, &1))
    assert Enum.any?(meta.warnings, &match?({:unexpected_frame_chunk, "ANMF", _}, &1))
    assert Enum.any?(meta.warnings, &match?({:invalid_chunk_header, "ANMF", _}, &1))
    assert %{data: _} = List.last(hd(meta.frames).chunks)
  end

  test "repeated profiles are retained and invalid profiles and feature flags are diagnostic" do
    exif = <<"MM", 42::16, 8::32, 0::16, 0::32>>

    file =
      riff([
        chunk("VP8X", vp8x(1, 1, 0x28)),
        chunk("VP8L", vp8l(1, 1)),
        chunk("EXIF", exif),
        chunk("EXIF", "not a TIFF"),
        chunk("XMP ", <<255, 0>>)
      ])

    result = FormatParser.parse(file)
    meta = result.intrinsics

    assert [%{data: ^exif, decoded: {:ok, _}}, %{decoded: {:error, :invalid_tiff_header}}] =
             meta.exif

    assert [%{data: <<255, 0>>}] = meta.xmp
    assert {:feature_flag_mismatch, :icc_profile} in meta.warnings
    assert {:feature_flag_mismatch, :xmp} in meta.warnings

    assert Enum.any?(
             meta.warnings,
             &match?({:invalid_profile, "EXIF", _, :invalid_tiff_header}, &1)
           )
  end

  test "metadata and total chunk budgets retain inventory without copying excessive payloads" do
    big = :binary.copy(<<0>>, 16 * 1024 * 1024 + 1)
    result = riff([chunk("BIG!", big), chunk("VP8L", vp8l(1, 1))]) |> FormatParser.parse()
    assert result.width_px == 1
    assert [%{metadata_omitted: true}, %{type: "VP8L"}] = result.intrinsics.chunks
    assert {:metadata_limit_reached, "BIG!", 12} in result.intrinsics.warnings

    result = riff(List.duplicate(chunk("NONE", <<>>), 10_001)) |> FormatParser.parse()
    assert length(result.intrinsics.chunks) == 10_000
    refute result.intrinsics.scan_complete
    assert Enum.any?(result.intrinsics.warnings, &match?({:chunk_limit_reached, _}, &1))
  end
end
