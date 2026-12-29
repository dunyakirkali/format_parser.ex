defmodule FormatParser.TarPaxTest do
  use ExUnit.Case, async: true

  alias FormatParser.Archive.TarPax

  @extents [%{offset: 512, size: 512}, %{offset: 2048, size: 512}, %{offset: 4096, size: 0}]

  defp record(key, value), do: record(key <> "=" <> value <> "\n")
  defp record(body), do: record_with_length(body, byte_size(body) + 2)

  defp record_with_length(body, length) do
    prefix = Integer.to_string(length) <> " "
    size = byte_size(prefix) + byte_size(body)
    if length == size, do: prefix <> body, else: record_with_length(body, size)
  end

  defp pax(pairs) do
    bytes = Enum.map_join(pairs, fn {key, value} -> record(key, value) end)
    assert {:ok, result} = TarPax.parse(bytes)
    result
  end

  defp sparse_v1 do
    pax([
      {"GNU.sparse.major", "1"},
      {"GNU.sparse.minor", "0"},
      {"GNU.sparse.name", "hole.bin"},
      {"GNU.sparse.realsize", "4096"}
    ])
  end

  defp padded(bytes), do: bytes <> :binary.copy(<<0>>, rem(512 - rem(byte_size(bytes), 512), 512))

  test "length-delimited UTF-8 paths, literal equals/newlines and duplicate deletion records" do
    result =
      pax([
        {"path", "older"},
        {"path", "café\nfile=a"},
        {"uname", "alice"},
        {"uname", ""},
        {"size", "123"}
      ])

    assert result.values["path"] == "café\nfile=a"
    assert result.values["uname"] == ""
    assert result.values["size"] == "123"
    assert length(result.records) == 5
    assert Enum.at(result.records, 1).value_length == byte_size("café\nfile=a")
    assert Enum.at(result.records, 3).deleted
    assert result.warnings == []
  end

  test "opaque extended attributes and invalid UTF-8 never leak values" do
    result =
      pax([
        {"SCHILY.xattr.secret", "payload"},
        {"VENDOR.binary", <<255, 0, 10, 61>>},
        {"hdrcharset", "BINARY"},
        {"path", "older"},
        {"path", <<255, 254>>}
      ])

    refute Map.has_key?(result.values, "SCHILY.xattr.secret")
    refute Map.has_key?(result.values, "VENDOR.binary")
    assert result.values["path"] == nil
    assert result.values["hdrcharset"] == "BINARY"
    assert [%{retained: false, value: nil, value_length: 7} | _] = result.records
    assert :tar_pax_opaque_value in result.warnings
  end

  test "malformed lengths, keywords, separators and trailing partial records are rejected" do
    for bytes <- [
          "0 path=foo\n",
          "-1 path=foo\n",
          "99999999 path=foo\n",
          "10 path=x",
          "8 pa=h\n",
          "6 =a\n",
          "7 p x=\n",
          record("path", "ok") <> "2",
          record(<<255>>, "x")
        ] do
      assert {:error, :tar_pax_invalid_record} = TarPax.parse(bytes)
    end
  end

  test "pax size, record count and retained value ceilings" do
    assert {:error, :tar_pax_size_limit} = TarPax.parse(:binary.copy(<<0>>, 1_048_577))
    assert {:error, :tar_pax_record_limit} = TarPax.parse(:binary.copy(record("z", ""), 8193))
    assert {:ok, result} = TarPax.parse(record("path", String.duplicate("x", 16_385)))
    assert result.values["path"] == nil
    assert result.warnings == [:tar_pax_opaque_value]
  end

  test "bounded unsigned decimals and fractional epoch timestamps" do
    assert TarPax.uint("092") == {:ok, 92}
    assert TarPax.uint("9223372036854775807") == {:ok, 9_223_372_036_854_775_807}

    for invalid <- ["", "-1", "1.5", "9223372036854775808", "123\n"] do
      assert TarPax.uint(invalid) == :error
    end

    assert {:ok,
            %{
              seconds: 1,
              nanoseconds: 234_567_890,
              precision_digits: 9,
              fraction_truncated: false
            }} =
             TarPax.timestamp("1.234567890")

    assert {:ok, %{seconds: -2, nanoseconds: 750_000_000, datetime: date}} =
             TarPax.timestamp("-1.25")

    assert DateTime.to_unix(date, :millisecond) == -1250

    assert {:ok, %{seconds: -1, nanoseconds: 999_999_999, fraction_truncated: true}} =
             TarPax.timestamp("-0.0000000001")

    assert {:ok, %{seconds: 0, nanoseconds: 123_456_789, fraction_truncated: true}} =
             TarPax.timestamp("+0.123456789123")

    for invalid <- ["", "1.", "1.2.3", "1.x", "x", "--2"] do
      assert TarPax.timestamp(invalid) == :error
    end
  end

  test "GNU pax sparse 0.0 preserves ordered repeated offset/numbytes records" do
    # Verified independently with GNU tar 1.35 on a synthetic 4 KiB sparse member.
    records =
      [{"GNU.sparse.size", "4096"}, {"GNU.sparse.numblocks", "3"}] ++
        Enum.flat_map(@extents, fn extent ->
          [
            {"GNU.sparse.offset", Integer.to_string(extent.offset)},
            {"GNU.sparse.numbytes", Integer.to_string(extent.size)}
          ]
        end)

    result = pax(records)
    assert result.values["GNU.sparse.offset"] == "4096"

    assert {:ok,
            %{
              version: {0, 0},
              logical_size: 4096,
              stored_size: 1024,
              map_bytes: 0,
              extent_count: 3,
              extents: @extents
            }} =
             TarPax.sparse(result, <<>>, 1024)

    assert {:error, :tar_sparse_stored_size_mismatch} = TarPax.sparse(result, <<>>, 1025)
  end

  test "GNU pax sparse 0.1 comma-separated map and terminal empty extent" do
    result =
      pax([
        {"GNU.sparse.size", "4096"},
        {"GNU.sparse.nblocks", "3"},
        {"GNU.sparse.name", "hole.bin"},
        {"GNU.sparse.map", "512,512,2048,512,4096,0"}
      ])

    assert {:ok, %{version: {0, 1}, stored_size: 1024, extent_count: 3, extents: @extents}} =
             TarPax.sparse(result, <<>>, 1024)
  end

  test "GNU pax sparse 1.0 prelude consumes padded map only" do
    map = padded("3\n512\n512\n2048\n512\n4096\n0\n")
    opaque = :binary.copy(<<255>>, 1024)

    assert {:ok,
            %{
              version: {1, 0},
              map_bytes: 512,
              logical_size: 4096,
              stored_size: 1024,
              extents: @extents
            }} =
             TarPax.sparse(sparse_v1(), map <> opaque, 1536)

    # Prefix-only access is sufficient; the file payload need not be supplied.
    assert {:ok, %{map_bytes: 512, stored_size: 1024}} =
             TarPax.sparse(sparse_v1(), map, 1536)
  end

  test "unsupported, truncated or inconsistent sparse map metadata fails closed" do
    assert :none = TarPax.sparse(pax([{"path", "ordinary"}]), <<>>, 5)

    assert {:error, :tar_sparse_unsupported_version} =
             TarPax.sparse(pax([{"GNU.sparse.major", "2"}, {"GNU.sparse.minor", "0"}]), <<>>, 0)

    assert {:error, :tar_sparse_invalid_padding} =
             TarPax.sparse(sparse_v1(), "1\n0\n1\n" <> :binary.copy("x", 512), 513)

    assert {:error, :tar_sparse_invalid_map} =
             TarPax.sparse(sparse_v1(), "2\n512\n512\n", 1536)

    assert {:error, :tar_sparse_extent_limit} =
             TarPax.sparse(sparse_v1(), padded("4097\n"), 512)

    for map <- ["512,512,2048,512,4096", "512,512,2048,512,4096,0,", "512,512,2048,512,4096,-1"] do
      p =
        pax([{"GNU.sparse.size", "4096"}, {"GNU.sparse.numblocks", "3"}, {"GNU.sparse.map", map}])

      assert {:error, :tar_sparse_invalid_map} = TarPax.sparse(p, <<>>, 1024)
    end
  end

  test "sparse extent validator rejects overlap, decreasing offsets, overflow and excessive count" do
    assert {:ok, %{extent_count: 3, extents: @extents}} =
             TarPax.validate_extents([{512, 512}, {2048, 512}, {4096, 0}], 4096, 1024)

    for extents <- [
          [{10, 10}, {19, 1}],
          [{20, 1}],
          [{1, -1}],
          [{-1, 1}],
          [{0, 18_446_744_073_709_551_616}]
        ] do
      assert {:error, :tar_sparse_invalid_extent} = TarPax.validate_extents(extents, 20, 20)
    end

    assert {:error, :tar_sparse_extent_limit} =
             TarPax.validate_extents(List.duplicate({0, 0}, 4097), 0, 0)
  end
end
