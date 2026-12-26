defmodule FormatParser.MOBITest do
  use ExUnit.Case, async: true

  @magic "BOOKMOBI"

  defp database(records, type_creator \\ @magic, attributes \\ 0) do
    count = length(records)
    name = <<"Sample", 0::size(26 * 8)>>
    first = 78 + 8 * count + 2

    {entries, _} =
      Enum.map_reduce(Enum.with_index(records), first, fn {data, i}, offset ->
        {<<offset::32, 0x40, i::24>>, offset + byte_size(data)}
      end)

    IO.iodata_to_binary([
      <<name::binary, attributes::16, 1::16, 100::32, 200::32, 0::32, 3::32, 0::32, 0::32,
        type_creator::binary, 77::32, 0::32, count::16>>,
      entries,
      <<0::16>>,
      records
    ])
  end

  defp book(tags, opts \\ []) do
    title = Keyword.get(opts, :title, "Sample title")
    size = Keyword.get(opts, :header_length, 264)
    version = Keyword.get(opts, :version, 6)

    body =
      tags
      |> Enum.map(fn {id, value} -> <<id::32, 8 + byte_size(value)::32, value::binary>> end)
      |> IO.iodata_to_binary()

    exth = <<"EXTH", 12 + byte_size(body)::32, length(tags)::32, body::binary>>

    values = %{
      24 => 2,
      28 => Keyword.get(opts, :encoding, 65_001),
      32 => 123,
      36 => version,
      84 => 16 + size + byte_size(exth),
      88 => byte_size(title),
      92 => 0x409,
      104 => 6,
      108 => Keyword.get(opts, :image_index, 2),
      128 => 0x40,
      168 => 0xFFFFFFFF,
      192 => 7,
      196 => 3,
      248 => 11,
      252 => 12
    }

    remaining =
      for offset <- 24..(16 + size - 4)//4, into: <<>>, do: <<Map.get(values, offset, 0)::32>>

    <<2::16, 0::16, 100::32, 1::16, 4096::16, Keyword.get(opts, :encryption, 0)::16, 0::16,
      "MOBI", size::32, remaining::binary, exth::binary, title::binary>>
  end

  test "Calibre-generated original hybrid file exposes metadata from both headers" do
    result = FormatParser.parse(File.read!("priv/test.mobi"))
    assert %FormatParser.Document{format: :mobi, nature: :document} = result
    meta = result.intrinsics
    assert meta.edition == :hybrid
    assert meta.palmdoc.compression == :palmdoc
    assert meta.full_name.value == "FormatParser sample"
    assert meta.metadata.author == ["FormatParser Test"]
    assert meta.metadata.subject == ["metadata", "testing"]
    assert meta.metadata.publisher == ["Test Publisher"]
    assert meta.metadata.isbn == ["9780000000002"]
    assert meta.metadata.language == ["en"]
    assert meta.mobi_header.version == 6
    assert meta.kf8.mobi_header.version == 8
    assert meta.kf8.full_name.value == meta.full_name.value
    assert meta.warnings == []
  end

  test "sequential records and repeated metadata, numeric fields and unknown IDs" do
    header =
      book([
        {100, "Ada"},
        {100, "Grace"},
        {105, "one"},
        {201, <<0::32>>},
        {202, <<1>>},
        {9999, <<0, 255, 7>>}
      ])

    result = FormatParser.parse(database([header, "text", <<0xFF, 0xD8, 0xFF>>, "GIF89a"]))
    meta = result.intrinsics
    assert meta.edition == :mobipocket
    assert meta.palm_database.version == 1
    assert meta.palm_database.creation_time_raw == 100
    assert meta.palm_database.record_count == 4
    assert Enum.map(meta.records, & &1.index) == [0, 1, 2, 3]
    assert hd(meta.records).offset == 112
    assert hd(meta.records).attributes == 0x40
    assert meta.metadata.author == ["Ada", "Grace"]
    assert meta.metadata.subject == ["one"]
    assert meta.metadata.cover_offset == [0]
    assert meta.image_references.cover.signature == :jpg
    assert meta.image_references.thumbnail.signature == :gif

    assert List.last(meta.exth.records) == %{
             id: 9999,
             length: 11,
             name: nil,
             raw: <<0, 255, 7>>,
             value: <<0, 255, 7>>
           }
  end

  test "Windows-1252 uses decoded display strings and preserves exact original bytes" do
    bytes = <<"Caf", 0xE9, " ", 0x80>>

    meta =
      FormatParser.parse(database([book([{100, bytes}], encoding: 1252, title: bytes)])).intrinsics

    assert meta.metadata.author == ["Café €"]
    assert meta.full_name == %{raw: bytes, value: "Café €"}
    assert hd(meta.exth.records).raw == bytes
  end

  test "KF8 header and encrypted book metadata remain readable without decrypting" do
    meta =
      FormatParser.parse(database([book([], version: 8, encryption: 2), "opaque text"])).intrinsics

    assert meta.edition == :kf8
    assert meta.palmdoc.encrypted
    assert meta.palmdoc.encryption_code == 2
    assert meta.mobi_header.fdst_index == 7
    assert meta.mobi_header.fdst_section_count == 3
    assert meta.mobi_header.fragment_index == 11
    assert meta.mobi_header.skeleton_index == 12
    refute Map.has_key?(meta.mobi_header, :first_text_record)
  end

  test "invalid hybrid boundary and cover indexes cannot point outside the database" do
    tags = [{121, <<3::32>>}, {201, <<100::32>>}]
    meta = FormatParser.parse(database([book(tags), "text"])).intrinsics
    assert meta.edition == :mobipocket
    assert :invalid_kf8_boundary in meta.warnings
    assert meta.image_references.cover == %{index: 102, invalid: true}
  end

  test "short legacy header cannot read absent fields from other records" do
    meta = FormatParser.parse(database([book([], header_length: 24), "text"])).intrinsics
    assert meta.mobi_header.version == 6
    assert meta.mobi_header.length == 24
    refute Map.has_key?(meta.mobi_header, :full_name_offset)
    assert is_nil(meta.full_name)
  end

  test "a different Palm database type does not identify as MOBI" do
    assert FormatParser.parse(database([book([])], "TEXtREAd")) == {:error, "Unknown"}
  end

  test "resource database flag is not interpreted as a Palm record directory" do
    assert FormatParser.parse(database([book([])], @magic, 1)).intrinsics.warnings ==
             [:resource_database_flag]
  end

  test "invalid record offsets, record count limits and all truncated prefixes" do
    full = database([book([{100, "Ada"}]), "text"])
    <<head::binary-size(78), _::32, rest::binary>> = full
    meta = FormatParser.parse(<<head::binary, 1::32, rest::binary>>).intrinsics
    assert meta.warnings == [:invalid_record_offsets]

    <<head::binary-size(76), _::16, rest::binary>> = full
    meta = FormatParser.parse(<<head::binary, 65_535::16, rest::binary>>).intrinsics
    assert meta.warnings == [:record_limit]

    for size <- 68..(byte_size(full) - 1) do
      assert %FormatParser.Document{format: :mobi} =
               FormatParser.parse(binary_part(full, 0, size))
    end
  end

  test "invalid EXTH sizes and header lengths preserve safely parsed information" do
    prefix = book([{100, "Ada"}])
    <<start::binary-size(16), "MOBI", _::32, rest::binary>> = prefix
    malformed = <<start::binary, "MOBI", 0xFFFFFFFF::32, rest::binary>>
    meta = FormatParser.parse(database([malformed])).intrinsics
    assert meta.palmdoc.text_length == 100
    assert meta.warnings == [:invalid_mobi_header_length]

    <<start::binary-size(280), "EXTH", length::32, _count::32, rest::binary>> = prefix
    bad = <<start::binary, "EXTH", length::32, 5000::32, rest::binary>>
    meta = FormatParser.parse(database([bad])).intrinsics
    assert :invalid_exth_header in meta.warnings

    <<id::32, _size::32, raw::binary>> = rest
    bad = <<start::binary, "EXTH", length::32, 1::32, id::32, 7::32, raw::binary>>
    meta = FormatParser.parse(database([bad])).intrinsics
    assert :invalid_exth_record in meta.warnings
  end
end
