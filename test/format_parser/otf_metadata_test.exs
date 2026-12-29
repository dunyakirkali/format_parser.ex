defmodule FormatParser.OTFMetadataTest do
  use ExUnit.Case, async: true
  import Bitwise

  defp metadata(path), do: FormatParser.parse(File.read!(path)).intrinsics
  defp font(m), do: hd(m.cff.fonts)

  defp sfnt(tag, data) do
    padding = :binary.copy(<<0>>, rem(4 - rem(byte_size(data), 4), 4))
    body = data <> padding
    checksum = for <<n::32 <- body>>, reduce: 0, do: (sum -> band(sum + n, 0xFFFFFFFF))

    <<"OTTO", 1::16, 16::16, 0::16, 0::16, tag::binary-4, checksum::32, 28::32,
      byte_size(data)::32, body::binary>>
  end

  defp cff_meta(tag, data), do: FormatParser.parse(sfnt(tag, data)).intrinsics

  defp index([], version), do: <<0::size(if(version == 1, do: 16, else: 32))>>

  defp index(objects, version) do
    count = length(objects)
    offsets = Enum.scan([1 | Enum.map(objects, &byte_size/1)], &+/2)
    offsets = for n <- offsets, into: <<>>, do: <<n::16>>

    <<count::size(if(version == 1, do: 16, else: 32)), 2, offsets::binary,
      IO.iodata_to_binary(objects)::binary>>
  end

  defp operand(n), do: <<29, n::signed-32>>
  defp op(n, code), do: operand(n) <> <<code>>

  test "existing Pecita CFF1 matches independent fontTools inventory" do
    m = metadata("priv/test.otf")
    assert m.complete and m.checksum_valid
    assert m.names.preferred.family == "Pecita"
    assert m.glyph_count == 4752
    assert m.cmap.unicode_codepoint_count == 4751
    assert m.cff.version == {1, 0}
    assert m.cff.string_index.count == 4523
    assert m.cff.global_subroutines.count == 0
    f = font(m)
    assert f.name == "Pecita"
    assert f.glyph_count == 4752
    assert f.font_bounding_box == [-640, -340, 2170, 660]
    assert f.charset.glyph_count == 4752
    assert f.encoding.predefined == :standard
    assert f.private_dict.local_subroutines.count == 2639
    assert f.private_dict.nominal_width == 455
    assert m.glyph_inventory.loca == nil
  end

  test "original CFF1 font has shared metadata and inert outline inventory" do
    m = metadata("priv/test-generated-cff.otf")
    assert m.complete and m.checksum_valid
    assert m.glyph_count == 5
    assert m.cmap.unicode_codepoint_count == 4
    assert m.names.preferred.family == "Synthetic CFF"
    assert [%{tag: "salt"}] = m.layout["GSUB"].features
    assert [%{tag: "kern"}] = m.layout["GPOS"].features
    assert m.extras.table_presence["COLR"].length == 28
    f = font(m)
    assert f.strings.full_name.value == "Synthetic CFF Regular"
    assert f.font_bounding_box == [20, 0, 420, 620]
    assert f.private_dict.blue_values_count == 4
    assert f.charstrings.count == 5
    refute Map.has_key?(f.charstrings, :data)
  end

  test "CFF2 uses a direct top DICT, 32-bit INDEX counts and FDArray" do
    m = metadata("priv/test-generated-cff2.otf")
    assert m.complete and m.checksum_valid
    assert m.cff.version == {2, 0}
    assert m.glyph_count == 5
    assert m.cmap.unicode_codepoint_count == 4
    assert m.variations["fvar"].axis_count == 1
    f = font(m)
    assert f.charstrings.count == 5
    assert f.font_dict_count == 1
    assert [%{private_dict: %{standard_width: 50}}] = f.font_dicts
    assert f.charset == nil and f.encoding == nil
  end

  defp cid_cff do
    name = index(["CID"], 1)
    strings = index(["ExampleRegistry", "ExampleOrdering"], 1)
    global = index(["PRIVATE-SUBROUTINE"], 1)
    cs = index(["PRIVATE-CHARSTRING", <<14>>], 1)
    # Fixed-width operands make offsets independent of the actual operand values.
    top = fn cs, charset, fd, select ->
      operand(391) <>
        operand(392) <>
        operand(0) <>
        <<12, 30>> <>
        op(cs, 17) <>
        op(charset, 15) <>
        operand(fd) <>
        <<12, 36>> <>
        operand(select) <> <<12, 37>>
    end

    offset =
      4 + byte_size(name) + byte_size(index([top.(0, 0, 0, 0)], 1)) + byte_size(strings) +
        byte_size(global)

    charset = <<0, 22::16>>
    select = <<3, 1::16, 0::16, 0, 2::16>>
    fd = index([<<>>], 1)

    dict =
      top.(
        offset,
        offset + byte_size(cs),
        offset + byte_size(cs) + byte_size(charset),
        offset + byte_size(cs) + byte_size(charset) + byte_size(fd)
      )

    <<1, 0, 4, 2>> <>
      name <> index([dict], 1) <> strings <> global <> cs <> charset <> fd <> select
  end

  test "CID registry/ordering, charset and FDSelect ranges are descriptors only" do
    m = cff_meta("CFF ", cid_cff())
    f = font(m)
    assert f.cid.registry.value == "ExampleRegistry"
    assert f.cid.ordering.value == "ExampleOrdering"
    assert f.cid.supplement == 0
    assert f.encoding == nil
    assert f.charset == %{offset: 156, format: 0, glyph_count: 2}
    assert f.font_dict_count == 1
    assert f.fd_select.range_count == 1
    assert m.cff.global_subroutines.count == 1
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE-CHARSTRING"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE-SUBROUTINE"
    refute :invalid_cff_fd_select in m.warnings
    bad = binary_part(cid_cff(), 0, byte_size(cid_cff()) - 1) <> <<3>>
    assert :invalid_cff_fd_select in cff_meta("CFF ", bad).warnings
  end

  test "CFF2 format 4 FDSelect, variable store and opaque glyph bytes" do
    # TopDICT references direct offsets after the global INDEX.
    top = fn cs, fd, select, store ->
      op(cs, 17) <> operand(fd) <> <<12, 36>> <> operand(select) <> <<12, 37>> <> op(store, 24)
    end

    global = index([], 2)
    cs = index([<<1>>, <<2>>], 2)
    fd = index([<<>>, <<>>], 2)
    select = <<4, 2::32, 0::32, 0::16, 1::32, 1::16, 2::32>>
    store_body = <<1::16, 8::32, 0::16, 1::16, 1::16, 0::16, 16_384::16, 16_384::16>>
    store = <<byte_size(store_body)::16, store_body::binary>>
    offset = 5 + byte_size(top.(0, 0, 0, 0)) + byte_size(global)

    top =
      top.(
        offset,
        offset + byte_size(cs),
        offset + byte_size(cs) + byte_size(fd),
        offset + byte_size(cs) + byte_size(fd) + byte_size(select)
      )

    data =
      <<2, 0, 5, byte_size(top)::16, top::binary, global::binary, cs::binary, fd::binary,
        select::binary, store::binary>>

    f = font(cff_meta("CFF2", data))
    assert f.fd_select.format == 4 and f.fd_select.range_count == 2
    assert f.variation_store.axis_count == 1
    assert f.variation_store.region_count == 1
  end

  test "large counts, bad first and descending INDEX offsets and truncated DICT are bounded" do
    for data <- [
          <<2, 0, 5, 0::16, 0xFFFFFFFF::32>>,
          <<2, 0, 5, 0::16, 2::32, 1, 0, 2, 3, 0, 0>>,
          <<2, 0, 5, 0::16, 2::32, 1, 1, 3, 2, 0, 0>>
        ] do
      assert :invalid_cff_header_or_index in cff_meta("CFF2", data).warnings
    end

    m = cff_meta("CFF2", <<2, 0, 5, 1::16, 29, 0::32>>)
    assert :invalid_cff_top_dict in m.warnings
  end

  test "truncated and fuzzed CFF payloads do not raise or misclassify" do
    data = cid_cff()

    for n <- 0..byte_size(data) do
      m = cff_meta("CFF ", binary_part(data, 0, n))
      assert is_map(m)
    end

    :rand.seed(:exsss, {52, 33, 99})

    for n <- 0..128 do
      body = for _ <- 1..max(n, 1), into: <<>>, do: <<:rand.uniform(256) - 1>>
      assert %FormatParser.Font{format: :otf} = FormatParser.parse(sfnt("CFF2", body))
    end

    assert FormatParser.parse(File.read!("priv/test.ttf")).format == :ttf
    assert FormatParser.parse(<<"wOFF", 0::32>>).format == :woff
    refute match?(%FormatParser.Font{format: :otf}, FormatParser.parse("OTTO is a name"))
  end
end
