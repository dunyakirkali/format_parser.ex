defmodule FormatParser.Font.WOFF do
  @moduledoc """
  Web Open Font Format 1.0 wrapper metadata and bounded SFNT reconstruction.
  Checks container lengths, directory, padding, offsets, overlaps and
  original table checksums; reuses standalone SFNT metadata readers.
  """
  import Bitwise
  alias FormatParser.Font
  alias FormatParser.Font.{SFNT, TTF, WOFFMetadata, WOFFZlib}
  @max_tables 1024
  @max_table 8 * 1024 * 1024
  @max_sfnt 16 * 1024 * 1024
  @max_metadata 1024 * 1024

  @doc "Reads WOFF1 header, directory, metadata and embedded SFNT descriptors."
  @spec parse(binary()) :: Font.t()
  def parse(file) do
    case header(file) do
      {:ok, header} ->
        parse_body(file, header)

      :error ->
        result(%{header: nil, tables: [], metadata: nil, private_data: nil}, %{}, [
          :truncated_woff_header
        ])
    end
  end

  defp header(
         <<"wOFF", flavor::binary-4, length::32, count::16, reserved::16, total::32, major::16,
           minor::16, meta_offset::32, meta_length::32, meta_original::32, priv_offset::32,
           priv_length::32, _::binary>>
       ) do
    {:ok,
     %{
       flavor: SFNT.tag(flavor),
       flavor_value: :binary.decode_unsigned(flavor),
       sfnt_format: sfnt_format(flavor),
       length: length,
       table_count: count,
       reserved: reserved,
       total_sfnt_size: total,
       version: {major, minor},
       metadata_offset: meta_offset,
       metadata_length: meta_length,
       metadata_original_length: meta_original,
       private_offset: priv_offset,
       private_length: priv_length
     }}
  end

  defp header(_), do: :error
  defp sfnt_format(<<0, 1, 0, 0>>), do: :ttf
  defp sfnt_format("true"), do: :ttf
  defp sfnt_format("OTTO"), do: :otf
  defp sfnt_format(_), do: nil

  defp parse_body(file, header) do
    {tables, directory_warnings, finish} = directory(file, header)
    {metadata, meta_warnings, meta_finish} = metadata(file, header, finish)
    {private, priv_warnings, final} = private(file, header, meta_finish)

    {embedded, checked_tables, embed_warnings} =
      embedded(file, header, tables, directory_warnings)

    totals = totals(tables, header)

    wrapper = %{
      header: header,
      tables: checked_tables,
      totals: totals,
      metadata: metadata,
      private_data: private
    }

    trailing = if final != byte_size(file), do: [:woff_trailing_or_missing_data], else: []

    warnings =
      header_warnings(file, header) ++
        directory_warnings ++
        meta_warnings ++
        priv_warnings ++ embed_warnings ++ trailing

    result(wrapper, embedded, warnings)
  end

  defp result(wrapper, embedded, warnings) do
    warnings = Enum.uniq(warnings ++ Map.get(embedded, :warnings, []))

    %Font{
      format: :woff,
      intrinsics:
        Map.merge(embedded, %{woff: wrapper, complete: warnings == [], warnings: warnings})
    }
  end

  defp header_warnings(file, h) do
    checks = [
      {h.length != byte_size(file), :woff_length_mismatch},
      {h.reserved != 0, :invalid_woff_reserved},
      {h.table_count not in 1..@max_tables, :woff_table_count_limit},
      {h.total_sfnt_size > @max_sfnt, :woff_sfnt_size_limit},
      {is_nil(h.sfnt_format), :unsupported_woff_flavor}
    ]

    for {true, warning} <- checks, do: warning
  end

  defp directory(file, h) when h.table_count in 1..@max_tables do
    case SFNT.slice(file, 44, h.table_count * 20) do
      nil -> {[], [:truncated_woff_directory], 44}
      data -> directory_records(file, data, h)
    end
  end

  defp directory(_, _), do: {[], [:invalid_woff_directory], 44}

  defp directory_records(file, data, h) do
    first = 44 + byte_size(data)

    tables =
      for <<tag::binary-4, offset::32, compressed::32, original::32, checksum::32 <- data>>,
        do: descriptor(file, first, tag, offset, compressed, original, checksum)

    tags = Enum.map(tables, & &1.tag)

    warnings = table_warnings(tables) ++ directory_order(tags)
    sorted = Enum.sort_by(tables, &{&1.offset, &1.compressed_length})
    {finish, physical_warnings} = Enum.reduce(sorted, {first, []}, &physical(file, &1, &2))
    expected = 12 + h.table_count * 16 + Enum.sum(Enum.map(tables, &align(&1.original_length)))

    warnings =
      if expected == h.total_sfnt_size, do: warnings, else: [:woff_sfnt_size_mismatch | warnings]

    {tables, Enum.uniq(warnings ++ physical_warnings), finish}
  end

  defp descriptor(file, first, tag, offset, compressed, original, checksum) do
    valid =
      offset >= first and offset + align(compressed) <= byte_size(file) and
        compressed <= original and rem(offset, 4) == 0 and SFNT.tag(tag) == tag

    %{
      tag: SFNT.tag(tag),
      offset: offset,
      compressed_length: compressed,
      original_length: original,
      original_checksum: checksum,
      compressed: compressed < original,
      valid: valid,
      aligned: rem(offset, 4) == 0,
      padding_valid: zero_padding?(file, offset + compressed, align(compressed) - compressed),
      compression_ratio: ratio(compressed, original),
      checksum_valid: nil
    }
  end

  defp table_warnings(tables) do
    Enum.flat_map(tables, fn item ->
      checks = [
        {not item.valid, :invalid_woff_table},
        {item.original_length > @max_table, :woff_table_size_limit}
      ]

      for {true, warning} <- checks, do: {item.tag, warning}
    end)
  end

  defp directory_order(tags) do
    checks = [
      {tags != Enum.sort(tags), :unsorted_woff_directory},
      {Enum.uniq(tags) != tags, :duplicate_woff_tag}
    ]

    for {true, warning} <- checks, do: warning
  end

  defp physical(file, item, {previous, warnings}) do
    finish = item.offset + align(item.compressed_length)

    warnings =
      cond do
        item.offset < previous -> [{item.tag, :woff_table_overlap} | warnings]
        item.offset > previous -> [{item.tag, :woff_table_gap} | warnings]
        true -> warnings
      end

    padding = align(item.compressed_length) - item.compressed_length

    warnings =
      if zero_padding?(file, item.offset + item.compressed_length, padding),
        do: warnings,
        else: [{item.tag, :invalid_woff_padding} | warnings]

    {max(previous, finish), warnings}
  end

  defp zero_padding?(file, offset, count) when count in 0..3,
    do: SFNT.slice(file, offset, count) == :binary.copy(<<0>>, count)

  defp metadata(
         _,
         %{metadata_offset: 0, metadata_length: 0, metadata_original_length: 0},
         finish
       ),
       do: {nil, [], finish}

  defp metadata(file, h, finish) do
    desc = %{
      offset: h.metadata_offset,
      compressed_length: h.metadata_length,
      original_length: h.metadata_original_length,
      compression_ratio: ratio(h.metadata_length, h.metadata_original_length)
    }

    valid =
      h.metadata_offset >= finish and h.metadata_offset - finish <= 3 and
        rem(h.metadata_offset, 4) == 0 and zero_padding?(file, finish, h.metadata_offset - finish) and
        h.metadata_length > 0 and h.metadata_original_length > 0 and metadata_before_private?(h)

    with true <- valid,
         true <-
           h.metadata_length <= @max_metadata and h.metadata_original_length <= @max_metadata,
         data when is_binary(data) <- SFNT.slice(file, h.metadata_offset, h.metadata_length),
         {:ok, xml} <- WOFFZlib.inflate(data, h.metadata_original_length),
         {:ok, value} <- WOFFMetadata.parse(xml) do
      {Map.put(desc, :properties, value), [], h.metadata_offset + h.metadata_length}
    else
      _ ->
        {Map.put(desc, :properties, nil), [:invalid_or_limited_woff_metadata],
         max(finish, h.metadata_offset + h.metadata_length)}
    end
  end

  defp metadata_before_private?(%{private_offset: 0}), do: true
  defp metadata_before_private?(h), do: h.metadata_offset + h.metadata_length <= h.private_offset

  defp private(_, %{private_offset: 0, private_length: 0}, finish), do: {nil, [], finish}

  defp private(file, h, finish) do
    valid =
      h.private_offset >= finish and h.private_offset - finish <= 3 and
        rem(h.private_offset, 4) == 0 and h.private_length > 0 and
        zero_padding?(file, finish, h.private_offset - finish) and
        h.private_offset + h.private_length <= byte_size(file)

    warnings = if valid, do: [], else: [:invalid_woff_private_data]

    {%{offset: h.private_offset, length: h.private_length, valid: valid}, warnings,
     max(finish, h.private_offset + h.private_length)}
  end

  defp embedded(_, _, tables, [_ | _]), do: {%{}, tables, [:woff_sfnt_not_reconstructed]}

  defp embedded(_, %{total_sfnt_size: size}, tables, []) when size > @max_sfnt,
    do: {%{}, tables, [:woff_sfnt_size_limit]}

  defp embedded(file, h, tables, []) do
    case rebuild(file, h, tables) do
      {:ok, sfnt} ->
        parsed = sfnt_metadata(sfnt, h.sfnt_format)
        verified = Map.new(parsed.tables, &{&1.tag, &1.checksum_valid})
        checked = Enum.map(tables, &Map.put(&1, :checksum_valid, verified[&1.tag]))
        {parsed, checked, []}

      {:error, tag} ->
        {%{}, tables, [{tag, :invalid_woff_compressed_table}]}
    end
  end

  defp sfnt_metadata(sfnt, nil) do
    state = SFNT.open(sfnt)

    %{
      sfnt: state.header,
      tables: state.tables,
      checksum_valid: state.checksum_valid,
      warnings: state.warnings
    }
  end

  defp sfnt_metadata(sfnt, format), do: TTF.parse_sfnt(sfnt, format).intrinsics

  defp rebuild(file, h, tables) do
    first = 12 + h.table_count * 16
    sorted = Enum.sort_by(tables, &{&1.offset, &1.compressed_length})

    case Enum.reduce_while(sorted, {[], [], first}, &rebuild_table(file, &1, &2)) do
      {:error, tag} ->
        {:error, tag}

      {records, bodies, _} ->
        {:ok, IO.iodata_to_binary([sfnt_header(h), Enum.sort(records), Enum.reverse(bodies)])}
    end
  end

  defp rebuild_table(file, item, {records, bodies, offset}) do
    bytes = SFNT.slice(file, item.offset, item.compressed_length)

    case decode(item, bytes) do
      {:ok, data} ->
        padding = :binary.copy(<<0>>, align(byte_size(data)) - byte_size(data))

        record =
          <<item.tag::binary-4, item.original_checksum::32, offset::32, item.original_length::32>>

        {:cont, {[record | records], [[data, padding] | bodies], offset + align(byte_size(data))}}

      :error ->
        {:halt, {:error, item.tag}}
    end
  end

  defp decode(%{compressed: false}, bytes), do: {:ok, bytes}
  defp decode(item, bytes), do: WOFFZlib.inflate(bytes, item.original_length)

  defp sfnt_header(h) do
    flavor = <<h.flavor_value::32>>
    exponent = floor(:math.log2(h.table_count))
    search = 16 * bsl(1, exponent)

    <<flavor::binary-4, h.table_count::16, search::16, exponent::16,
      h.table_count * 16 - search::16>>
  end

  defp totals(tables, h) do
    compressed = Enum.sum(Enum.map(tables, & &1.compressed_length))
    original = Enum.sum(Enum.map(tables, & &1.original_length))

    %{
      compressed_table_bytes: compressed,
      original_table_bytes: original,
      compressed_table_count: Enum.count(tables, & &1.compressed),
      compression_ratio: ratio(compressed, original),
      container_ratio: ratio(h.length, h.total_sfnt_size)
    }
  end

  defp align(n), do: n + rem(4 - rem(n, 4), 4)
  defp ratio(_, 0), do: nil
  defp ratio(a, b), do: a / b
end
