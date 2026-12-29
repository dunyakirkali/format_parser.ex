defmodule FormatParser.IsoRockRidgeTest do
  use ExUnit.Case, async: true

  alias FormatParser.Archive.IsoRockRidge

  @sp <<"SP", 7, 1, 0xBE, 0xEF, 0>>
  @st <<"ST", 4, 1>>
  @block 2048

  defp field(id, body, version \\ 1),
    do: <<id::binary, byte_size(body) + 4, version, body::binary>>

  defp both(n), do: <<n::little-32, n::big-32>>
  defp ce(lba, offset, length), do: field("CE", both(lba) <> both(offset) <> both(length))
  defp nm(flags, content), do: field("NM", <<flags, content::binary>>)
  defp sl(flags, parts), do: field("SL", <<flags, parts::binary>>)
  defp component(flags, content \\ <<>>), do: <<flags, byte_size(content), content::binary>>

  defp parse(bytes, file \\ <<>>, budget \\ 65_536),
    do: IsoRockRidge.parse(file, bytes, @block, 0, budget)

  test "root SUSP discovery respects exact indicator and declared skip bytes" do
    assert {:ok, %{skip_bytes: 0, root_skip_bytes: 0}} = IsoRockRidge.discover_skip(@sp)
    prefix = :binary.copy(<<0xAB>>, 14)
    shifted = prefix <> <<"SP", 7, 1, 0xBE, 0xEF, 14>> <> @st

    assert {:ok, %{skip_bytes: 14, root_skip_bytes: 14}} = IsoRockRidge.discover_skip(shifted)
    assert %{sharing: %{skip_bytes: 14}} = IsoRockRidge.parse(<<>>, shifted, @block, 14)
    assert :none = IsoRockRidge.discover_skip(prefix <> @sp)
    assert :none = IsoRockRidge.discover_skip(<<"SP", 7, 1, 0, 0, 0>>)
    assert :none = IsoRockRidge.discover_skip(<<"SP", 7, 1, 0xBE, 0xEF>>)
  end

  test "Rock Ridge identification, POSIX fields, device number and relocation descriptors" do
    er = field("ER", <<10, 4, 3, 1, "RRIP_1991A", "desc", "src">>)
    px = field("PX", Enum.map_join([0o120777, 2, 1000, 1001, 42], &both/1))
    pn = field("PN", both(5) <> both(9))
    rr = field("RR", <<255>>)

    meta =
      parse(
        @sp <>
          er <>
          px <>
          pn <> rr <> field("CL", both(123)) <> field("PL", both(25)) <> field("RE", <<>>) <> @st
      )

    assert meta.rock_ridge

    assert [%{identifier: "RRIP_1991A", descriptor: "desc", source: "src", version: 1}] =
             meta.extensions

    assert %{
             mode: 0o120777,
             kind: :symlink,
             permissions: 0o777,
             uid: 1000,
             gid: 1001,
             link_count: 2,
             serial: 42
           } = meta.posix

    assert %{high: 5, low: 9, raw: 21_474_836_489} = meta.device
    assert meta.child_link_lba == 123 and meta.parent_link_lba == 25 and meta.relocated
    assert meta.rr_flags.raw == 255 and meta.rr_flags.px and meta.rr_flags.tf
    assert meta.warnings == []
  end

  test "legacy PX without serial and mismatched both-endian data" do
    good = field("PX", Enum.map_join([0o100644, 1, 100, 200], &both/1))
    assert %{posix: %{serial: nil, kind: :file}} = parse(good)
    corrupt = field("PX", <<1::little-32, 2::big-32>> <> Enum.map_join([1, 100, 200], &both/1))
    assert %{posix: nil, warnings: [:iso_rr_invalid_posix]} = parse(corrupt)

    assert %{child_link_lba: nil, warnings: [:iso_rr_invalid_relocation]} =
             parse(field("CL", <<1::little-32, 2::big-32>>))
  end

  test "short and long TF times preserve timezone and centiseconds" do
    short = field("TF", <<3, 124, 12, 24, 12, 30, 0, 4, 124, 12, 25, 0, 0, 0, 0>>)
    long = field("TF", <<0x84, "2024122412300042", -4::signed-8>>)
    meta = parse(short <> long)

    assert %{
             datetime: ~U[2024-12-24 11:30:00.000000Z],
             local_time: ~N[2024-12-24 12:30:00],
             utc_offset_minutes: 60,
             precision: :second
           } =
             meta.timestamps.created_at

    assert %{
             datetime: ~U[2024-12-24 13:30:00.420000Z],
             local_time: ~N[2024-12-24 12:30:00.42],
             utc_offset_minutes: -60,
             precision: :centisecond
           } =
             meta.timestamps.accessed_at

    assert meta.warnings == []
    bad = field("TF", <<1, 124, 99, 24, 12, 30, 0, 4>>)
    assert %{timestamps: %{}, warnings: [:iso_rr_invalid_timestamp]} = parse(bad)
  end

  test "NM and SL components continue across a checked SUSP continuation area" do
    suffix =
      nm(0, "é.txt") <>
        sl(0, component(0, "ectory") <> component(4) <> component(0, "target")) <> @st

    offset = 17
    file = :binary.copy(<<0>>, @block + offset) <> suffix

    root =
      nm(1, "caf") <>
        sl(1, component(8) <> component(1, "dir")) <> ce(1, offset, byte_size(suffix)) <> @st

    meta = parse(root, file)
    assert meta.name == "café.txt"
    assert meta.symlink == "/directory/../target"

    assert [
             %{kind: :root, content: "/"},
             %{kind: :name, content: "directory"},
             %{kind: :parent, content: ".."},
             %{kind: :name, content: "target"}
           ] = meta.symlink_components

    assert meta.continuation_bytes == byte_size(suffix)
    assert [%{lba: 1, offset: 17, absolute_offset: 2065}] = meta.continuations
    assert meta.warnings == []
  end

  test "incomplete, invalid UTF-8 and unresolved legacy components do not become usable paths" do
    assert %{name: nil, warnings: [:iso_rr_incomplete_name]} = parse(nm(1, "a"))
    assert %{name: nil, warnings: [:iso_rr_invalid_name_encoding]} = parse(nm(0, <<255>>))
    assert %{name: "."} = parse(nm(2, <<>>))
    assert %{name: ".."} = parse(nm(4, <<>>))

    assert %{symlink: nil, warnings: [:iso_rr_incomplete_symlink]} =
             parse(sl(1, component(1, "part")))

    assert %{symlink: nil, warnings: [:iso_rr_opaque_symlink_component]} =
             parse(sl(0, component(16)))

    assert %{symlink: nil, warnings: [:iso_rr_invalid_symlink]} =
             parse(sl(0, component(1, "part")))
  end

  test "continuation cycles, bounds, mismatched mirrors and caller budget" do
    loop = ce(1, 0, 28)
    file = :binary.copy(<<0>>, @block) <> loop
    assert %{continuation_bytes: 28, warnings: [:iso_susp_continuation_cycle]} = parse(loop, file)

    assert %{continuation_bytes: 0, warnings: [:iso_susp_continuation_limit]} =
             parse(loop, file, 27)

    assert %{continuation_bytes: 0, warnings: [:iso_susp_continuation_bounds]} = parse(loop, <<>>)

    assert %{continuation_bytes: 0, warnings: [:iso_susp_invalid_continuation]} =
             parse(ce(0, @block, 1), file)

    invalid = field("CE", <<1::little-32, 2::big-32>> <> both(0) <> both(1))

    assert %{continuation_bytes: 0, warnings: [:iso_susp_invalid_continuation]} =
             parse(invalid, file)
  end

  test "continuation chain depth and entry limits are bounded" do
    area = fn lba ->
      padded = ce(lba, 0, 28)
      padded <> :binary.copy(<<0>>, @block - byte_size(padded))
    end

    file = :binary.copy(<<0>>, @block) <> Enum.map_join(2..10, area)

    assert %{continuation_bytes: 224, warnings: [:iso_susp_continuation_depth]} =
             parse(ce(1, 0, 28), file)

    many = :binary.copy(field("PD", <<>>), 513)
    file = :binary.copy(<<0>>, @block) <> many
    result = parse(ce(1, 0, byte_size(many)), file)
    assert length(result.entries) == 512
    assert :iso_susp_entry_limit in result.warnings
  end

  test "unknown system use data stays opaque, and ST terminates the area" do
    result = parse(field("AA", "PRIVATE PAYLOAD") <> @st <> nm(0, "hidden"))

    assert [%{id: "AA", length: 19, version: 1, source: :system_use}, %{id: "ST"}] =
             result.entries

    refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE PAYLOAD"
    assert result.name == nil
    assert result.warnings == []

    assert %{name: nil, warnings: [:iso_susp_unsupported_entry_version]} =
             parse(field("NM", <<0, "a">>, 2))

    assert %{warnings: [:iso_susp_invalid_entry_length]} = parse(<<"NM", 3, 1>>)
  end

  test "seeded malformed system-use areas do not raise or read external paths" do
    :rand.seed(:exsss, {42, 17, 100})

    for _ <- 1..300 do
      bytes = :binary.list_to_bin(for _ <- 1..50, do: :rand.uniform(256) - 1)
      assert %{continuation_bytes: 0, warnings: warnings} = parse(bytes, <<>>, 0)
      assert is_list(warnings)
    end
  end
end
