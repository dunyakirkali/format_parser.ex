defmodule FormatParser.DuckDBCatalogTest do
  use ExUnit.Case, async: true
  alias FormatParser.Data.DuckDBCatalog

  defp field(id, value), do: <<id::little-16>> <> value
  defp small_string(value), do: <<byte_size(value)>> <> value
  defp stop, do: <<255, 255>>

  defp schema(name) do
    field(99, <<2>>) <>
      field(100, <<1>>) <>
      field(100, <<2>>) <>
      field(102, small_string(name)) <>
      field(105, <<0>>) <> stop() <> stop()
  end

  test "exact checksum-independent catalog stream from original DuckDB v1.1 fixture" do
    file = File.read!("priv/test.duckdb")
    first = 12_288 + 8
    second = 12_288 + 15 * 262_144 + 8 + 6 * 4088

    stream =
      binary_part(file, first + 8, 4080) <> binary_part(file, second + 8, 4080)

    result = DuckDBCatalog.parse(stream)
    assert result.complete
    assert result.declared_count == 20
    assert result.consumed_bytes == 4577
    assert Enum.count(result.entries, &(&1.type == :schema)) == 3
    tables = Enum.filter(result.entries, &(&1.type == :table))
    assert length(tables) == 17
    bank = Enum.find(tables, &(&1.name == "bank_failures"))
    assert bank.row_count == 545
    assert length(bank.columns) == 7
    assert hd(bank.columns).logical_type.name == :bigint
  end

  test "empty, simple schema, and trailing metadata sub-block padding" do
    assert %{complete: true, entries: [], consumed_bytes: 5} =
             DuckDBCatalog.parse(field(100, <<0>>) <> stop() <> <<0, 0>>)

    data = field(100, <<1>>) <> schema("test") <> stop()
    result = DuckDBCatalog.parse(data <> <<0, 0, 0>>)
    assert result.complete
    assert result.consumed_bytes == byte_size(data)
    assert [%{name: "test", type: :schema}] = result.entries
  end

  test "unknown field is not scanned across even if following bytes look like valid entries" do
    data = field(100, <<3>>) <> schema("one") <> <<0, 0>> <> schema("two") <> stop()

    assert %{
             complete: false,
             declared_count: 3,
             entries: [%{name: "one"}],
             warnings: [:unexpected_catalog_field]
           } =
             DuckDBCatalog.parse(data)
  end

  test "known view prefix is retained without exposing SQL or parsing its query tree" do
    entry =
      field(99, <<3>>) <>
        field(100, <<1>>) <>
        field(100, <<3>>) <>
        field(102, small_string("main")) <>
        field(105, <<0>>) <>
        field(106, small_string("PRIVATE QUERY")) <>
        field(200, small_string("my_view")) <>
        field(203, <<1, 0, 0>>) <> stop()

    result = DuckDBCatalog.parse(field(100, <<1>>) <> entry <> stop())
    assert not result.complete
    assert [%{type: :view, name: "my_view", sql_bytes: 13, complete: false}] = result.entries
    refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE QUERY"
  end

  test "malformed or over-budget catalog count and integers fail explicitly" do
    assert %{complete: false, warnings: [:catalog_entry_limit]} =
             DuckDBCatalog.parse(field(100, <<0x81, 0x20>>))

    assert %{complete: false, warnings: [:invalid_catalog_varint]} =
             DuckDBCatalog.parse(field(100, :binary.copy(<<0x80>>, 10)))

    assert %{complete: false, warnings: [:catalog_varint_overflow]} =
             DuckDBCatalog.parse(field(100, :binary.copy(<<0xFF>>, 9) <> <<2>>))

    assert %{complete: false, warnings: [:catalog_input_limit]} =
             DuckDBCatalog.parse(:binary.copy(<<0>>, 8 * 1024 * 1024 + 1))
  end

  test "all proper truncations of a complete schema catalog are rejected without crashing" do
    data = field(100, <<1>>) <> schema("test") <> stop()

    for length <- 0..(byte_size(data) - 1) do
      refute DuckDBCatalog.parse(binary_part(data, 0, length)).complete
    end
  end
end
