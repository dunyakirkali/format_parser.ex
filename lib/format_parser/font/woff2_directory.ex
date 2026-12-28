defmodule FormatParser.Font.WOFF2Directory do
  @moduledoc """
  WOFF2 variable-length table directory and transform descriptors.
  Offsets refer to the declared decompressed stream, not to file bytes.
  No table payloads are decoded.
  """
  import Bitwise
  alias FormatParser.Font.SFNT
  @max_tables 1024
  @known_tags {
    "cmap",
    "head",
    "hhea",
    "hmtx",
    "maxp",
    "name",
    "OS/2",
    "post",
    "cvt ",
    "fpgm",
    "glyf",
    "loca",
    "prep",
    "CFF ",
    "VORG",
    "EBDT",
    "EBLC",
    "gasp",
    "hdmx",
    "kern",
    "LTSH",
    "PCLT",
    "VDMX",
    "vhea",
    "vmtx",
    "BASE",
    "GDEF",
    "GPOS",
    "GSUB",
    "EBSC",
    "JSTF",
    "MATH",
    "CBDT",
    "CBLC",
    "COLR",
    "CPAL",
    "SVG ",
    "sbix",
    "acnt",
    "avar",
    "bdat",
    "bloc",
    "bsln",
    "cvar",
    "fdsc",
    "feat",
    "fmtx",
    "fvar",
    "gvar",
    "hsty",
    "just",
    "lcar",
    "mort",
    "morx",
    "opbd",
    "prop",
    "trak",
    "Zapf",
    "Silf",
    "Glat",
    "Gloc",
    "Feat",
    "Sill"
  }

  @doc "Reads a bounded table directory following the fixed 48-byte header."
  @spec parse(binary(), non_neg_integer()) :: {list(), binary() | nil, list()}
  def parse(data, count) when count in 1..@max_tables,
    do: entries(data, count, 0, 0, 48, [], [])

  def parse(_, _), do: {[], nil, [:woff2_table_count_limit]}

  defp entries(data, 0, _, _, _, acc, warnings),
    do: {Enum.reverse(acc), data, Enum.reverse(warnings)}

  defp entries(data, remaining, index, offset, position, acc, warnings) do
    case entry(data, index, offset, position) do
      {:ok, value, rest, issues} ->
        entries(
          rest,
          remaining - 1,
          index + 1,
          offset + value.stream_length,
          position + value.directory_length,
          [value | acc],
          Enum.reverse(issues, warnings)
        )

      :error ->
        {Enum.reverse(acc), nil,
         Enum.reverse([{:invalid_woff2_directory_entry, index} | warnings])}
    end
  end

  defp entry(<<flags, tail::binary>> = data, index, offset, position) do
    known = band(flags, 63)
    version = bsr(flags, 6)

    with {:ok, raw_tag, rest} <- tag(known, tail),
         {:ok, original, rest} <- base128(rest),
         transform = transform(raw_tag, version),
         {:ok, length, rest} <- stream_length(rest, original, transform) do
      transformed = transform != :none

      value = %{
        index: index,
        tag: SFNT.tag(raw_tag),
        flags: flags,
        known_tag_index: if(known < 63, do: known),
        transform_version: version,
        transform: transform,
        transformed: transformed,
        original_length: original,
        transform_length: if(transformed, do: length),
        stream_offset: offset,
        stream_length: length,
        directory_offset: position,
        directory_length: byte_size(data) - byte_size(rest),
        checksum_valid: nil
      }

      {:ok, value, rest, entry_warnings(value, raw_tag)}
    else
      _ -> :error
    end
  end

  defp entry(_, _, _, _), do: :error

  defp tag(63, <<tag::binary-4, rest::binary>>), do: {:ok, tag, rest}
  defp tag(n, rest) when n < 63, do: {:ok, elem(@known_tags, n), rest}
  defp tag(_, _), do: :error

  defp transform(tag, 3) when tag in ["glyf", "loca"], do: :none
  defp transform("glyf", 0), do: :glyf
  defp transform("loca", 0), do: :loca
  defp transform(tag, _) when tag in ["glyf", "loca"], do: :unsupported
  defp transform(_, 0), do: :none
  defp transform("hmtx", 1), do: :hmtx
  defp transform(_, _), do: :unsupported

  defp stream_length(rest, original, :none), do: {:ok, original, rest}
  defp stream_length(rest, _, _), do: base128(rest)

  defp entry_warnings(value, raw) do
    checks = [
      {value.tag != raw, :invalid_woff2_table_tag},
      {value.transform == :unsupported, :unsupported_woff2_transform},
      {value.transform == :loca and value.stream_length != 0,
       :invalid_woff2_loca_transform_length},
      {value.transform in [:glyf, :hmtx] and value.stream_length == 0,
       :invalid_woff2_transform_length},
      {value.stream_offset + value.stream_length > 0xFFFFFFFF, :woff2_stream_size_overflow}
    ]

    for {true, warning} <- checks, do: {value.index, value.tag, warning}
  end

  @doc "Decodes a canonical UIntBase128 uint32, rejecting leading zeros, overlong values and overflow."
  @spec base128(binary()) :: {:ok, non_neg_integer(), binary()} | :error
  def base128(<<0x80, _::binary>>), do: :error
  def base128(data), do: base128(data, 0, 0)

  defp base128(<<byte, rest::binary>>, acc, count) when count < 5 do
    next = bsl(acc, 7) + band(byte, 127)

    cond do
      next > 0xFFFFFFFF -> :error
      band(byte, 128) == 0 -> {:ok, next, rest}
      true -> base128(rest, next, count + 1)
    end
  end

  defp base128(_, _, _), do: :error

  @doc "Reads any valid 255UInt16 encoding, including alternate encodings of the same integer."
  @spec uint255(binary()) :: {:ok, non_neg_integer(), binary()} | :error
  def uint255(<<n, rest::binary>>) when n < 253, do: {:ok, n, rest}
  def uint255(<<253, n::16, rest::binary>>), do: {:ok, n, rest}
  def uint255(<<254, n, rest::binary>>), do: {:ok, 506 + n, rest}
  def uint255(<<255, n, rest::binary>>), do: {:ok, 253 + n, rest}
  def uint255(_), do: :error

  @doc "Checks per-font tags and the required glyf/loca transform pairing."
  @spec font_warnings(list(), boolean(), atom() | nil) :: list()
  def font_warnings(tables, collection, flavor) do
    tags = Enum.map(tables, & &1.tag)
    glyf = Enum.find(tables, &(&1.tag == "glyf"))
    loca = Enum.find(tables, &(&1.tag == "loca"))
    hmtx = Enum.find(tables, &(&1.tag == "hmtx"))

    warnings =
      if Enum.uniq(tags) == tags, do: [], else: [:duplicate_woff2_table_tag]

    warnings ++ pair_warnings(glyf, loca, collection) ++ hmtx_warnings(hmtx, glyf, flavor)
  end

  defp pair_warnings(nil, nil, _), do: []
  defp pair_warnings(nil, _, _), do: [:missing_woff2_glyf]
  defp pair_warnings(_, nil, _), do: [:missing_woff2_loca]

  defp pair_warnings(glyf, loca, collection) do
    checks = [
      {glyf.transform_version != loca.transform_version, :mismatched_woff2_glyf_loca_transform},
      {glyf.index >= loca.index, :invalid_woff2_glyf_loca_order},
      {collection and loca.index != glyf.index + 1, :nonadjacent_woff2_collection_glyf_loca}
    ]

    for {true, warning} <- checks, do: warning
  end

  defp hmtx_warnings(%{transform: :hmtx}, glyf, flavor)
       when is_nil(glyf) or flavor != :ttf, do: [:invalid_woff2_hmtx_transform_flavor]

  defp hmtx_warnings(_, _, _), do: []
end
