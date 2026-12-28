defmodule FormatParser.Archive.ZIPEntry do
  @moduledoc """
  ZIP central and local header metadata. Verifies local header fields and
  optional data descriptors using central sizes, never scans or inflates
  compressed bytes.
  """
  import Bitwise
  alias FormatParser.Archive.{ZIPExtras, ZIPFields}

  @doc "Reads a central directory entry and consumes only its header fields."
  @spec central(binary(), non_neg_integer(), non_neg_integer()) ::
          {:ok, map(), binary(), list()} | :error
  def central(
        <<"PK", 1, 2, made::little-16, needed::little-16, raw_flags::little-16, method::little-16,
          time::little-16, date::little-16, crc::little-32, compressed::little-32,
          size::little-32, n::little-16, e::little-16, c::little-16, disk::little-16,
          internal::little-16, external::little-32, offset::little-32, rest::binary>>,
        index,
        field_budget
      )
      when n + e + c <= byte_size(rest) do
    <<name::binary-size(n), extra::binary-size(e), comment::binary-size(c), tail::binary>> = rest
    raw = %{size: size, compressed_size: compressed, local_offset: offset, disk_start: disk}
    flags = ZIPFields.flags(raw_flags)
    {ext, warnings} = ZIPExtras.parse(extra, required(raw), :central, field_budget)
    resolved = resolve(raw, ext[:zip64])
    {name_text, name_encoding, nw} = ZIPExtras.unicode_text(name, flags.utf8, ext[:unicode_path])

    {comment_text, comment_encoding, cw} =
      ZIPExtras.unicode_text(comment, flags.utf8, ext[:unicode_comment])

    platform = bsr(made, 8)
    attributes = ZIPFields.attributes(external, platform, name_text)
    paths = Enum.uniq(ZIPFields.path_issues(name_text) ++ raw_path_issues(name))

    value =
      Map.merge(resolved, %{
        index: index,
        name: name_text,
        name_encoding: name_encoding,
        raw_name: name,
        comment: comment_text,
        comment_encoding: comment_encoding,
        name_length: n,
        extra_length: e,
        comment_length: c,
        version_made_by: ZIPFields.version(made),
        platform_id: platform,
        platform: ZIPFields.platform(platform),
        version_needed: ZIPFields.version(needed),
        flags: flags,
        method_id: method,
        method: ZIPFields.method(method),
        crc32: crc,
        crc_verified: false,
        dos_modified: ZIPFields.dos_time(date, time),
        dos_date: date,
        dos_time: time,
        extra: clean_extra(ext, name, comment),
        internal_attributes: internal,
        text_file: band(internal, 1) != 0,
        external_attributes: attributes,
        kind: attributes.kind,
        path_issues: paths,
        zip64: Map.has_key?(ext, :zip64),
        zip64_sizes:
          Map.has_key?(required(raw), :size) or Map.has_key?(required(raw), :compressed_size),
        compression_ratio: ZIPFields.ratio(resolved.compressed_size, resolved.size)
      })

    {:ok, value, tail, warnings ++ nw ++ cw ++ field_warnings(value)}
  end

  def central(_, _, _), do: :error

  defp required(raw) do
    raw |> Enum.filter(fn {key, value} -> value == sentinel(key) end) |> Map.new()
  end

  defp sentinel(:disk_start), do: 0xFFFF
  defp sentinel(_), do: 0xFFFFFFFF

  defp resolve(raw, values),
    do:
      Map.new(raw, fn {key, value} ->
        {key, if(value == sentinel(key), do: (values || %{})[key], else: value)}
      end)

  defp clean_extra(extra, name, comment) do
    Enum.reduce([{:unicode_path, name}, {:unicode_comment, comment}], extra, fn {key, raw}, acc ->
      case acc[key] do
        %{crc32: crc} ->
          Map.put(acc, key, %{
            crc32: crc,
            crc_matches: if(is_binary(raw), do: :erlang.crc32(raw) == crc)
          })

        _ ->
          acc
      end
    end)
  end

  defp raw_path_issues(name) do
    {text, _, _} = ZIPFields.text(name, String.valid?(name))
    ZIPFields.path_issues(text)
  end

  defp field_warnings(value) do
    checks = [
      {value.name == "", :empty_zip_entry_name},
      {value.method_id == 99 and value.flags.encrypted and value.extra[:aes] == nil,
       :missing_zip_aes_extra},
      {value.extra[:aes] != nil and value.method_id != 99, :inconsistent_zip_aes_method},
      {value.method_id == 0 and not value.flags.encrypted and is_integer(value.size) and
         is_integer(value.compressed_size) and value.size != value.compressed_size,
       :invalid_zip_stored_sizes}
    ]

    for {true, warning} <- checks, do: warning
  end

  @doc "Reads a local header with exact bounded name and extra metadata."
  @spec local(binary(), non_neg_integer(), non_neg_integer(), map()) ::
          {:ok, map(), list()} | :error
  def local(file, offset, limit, budget) do
    with <<"PK", 3, 4, needed::little-16, flags::little-16, method::little-16, time::little-16,
           date::little-16, crc::little-32, compressed::little-32, size::little-32, n::little-16,
           e::little-16>> <- ZIPFields.slice(file, offset, 30),
         true <- n + e <= budget.bytes and offset + 30 + n + e <= limit,
         <<name::binary-size(n), extra::binary-size(e)>> <-
           ZIPFields.slice(file, offset + 30, n + e) do
      raw = %{size: size, compressed_size: compressed}
      flags = ZIPFields.flags(flags)
      {ext, warnings} = ZIPExtras.parse(extra, required(raw), :local, budget.fields)
      resolved = resolve(raw, ext[:zip64])
      {name_text, encoding, nw} = ZIPExtras.unicode_text(name, flags.utf8, ext[:unicode_path])

      value =
        Map.merge(resolved, %{
          offset: offset,
          header_length: 30 + n + e,
          data_offset: offset + 30 + n + e,
          raw_name: name,
          name: name_text,
          name_encoding: encoding,
          name_length: n,
          extra_length: e,
          path_issues: Enum.uniq(ZIPFields.path_issues(name_text) ++ raw_path_issues(name)),
          version_needed: ZIPFields.version(needed),
          flags: flags,
          method_id: method,
          method: ZIPFields.method(method),
          crc32: crc,
          crc_verified: false,
          dos_modified: ZIPFields.dos_time(date, time),
          dos_date: date,
          dos_time: time,
          extra: clean_extra(ext, name, nil),
          zip64: Map.has_key?(ext, :zip64),
          zip64_sizes: map_size(required(raw)) > 0
        })

      {:ok, value, warnings ++ nw}
    else
      _ -> :error
    end
  end

  @doc "Checks a local record and data descriptor against the central entry, without reading payload."
  @spec verify(binary(), map(), map(), map()) :: {map(), list(), map()}
  def verify(file, entry, header, budget) do
    cond do
      not is_integer(entry.disk_start) or not is_integer(header.disk) or
          entry.disk_start != header.disk ->
        {Map.put(entry, :local_header, %{available: false, reason: :other_or_unknown_disk}), [],
         budget}

      not is_integer(entry.local_offset) ->
        {Map.put(entry, :local_header, %{available: false, reason: :unresolved_offset}),
         [:unresolved_zip_local_offset], budget}

      true ->
        verify_local(file, entry, header.directory_offset, budget)
    end
  end

  @doc "Charges the shared local header byte and extra-field inventory budgets."
  @spec spend_local(map(), map()) :: map()
  def spend_local(budget, local),
    do: %{
      bytes: budget.bytes - local.name_length - local.extra_length,
      fields: budget.fields - length(local.extra.fields)
    }

  defp verify_local(file, entry, limit, budget) do
    case local(file, entry.local_offset, limit, budget) do
      {:ok, local, warnings} ->
        {value, issues} = verify_extent(file, entry, local, limit)

        {Map.put(entry, :local_header, Map.delete(value, :raw_name)), warnings ++ issues,
         spend_local(budget, local)}

      :error ->
        {Map.put(entry, :local_header, %{available: false, reason: :invalid_or_limited_header}),
         [:invalid_or_limited_zip_local_header], budget}
    end
  end

  defp verify_extent(file, entry, local, limit) do
    warnings = compare_headers(entry, local)
    size = entry.compressed_size

    if is_integer(size) and local.data_offset + size <= limit do
      finish = local.data_offset + size
      {descriptor, dw} = descriptor(file, entry, local, finish, limit)
      ending = finish + if(descriptor, do: descriptor.length, else: 0)

      {Map.merge(local, %{
         available: true,
         data_end: finish,
         extent_end: ending,
         descriptor: descriptor,
         valid: warnings == [] and dw == []
       }), warnings ++ dw}
    else
      {Map.merge(local, %{available: true, valid: false}),
       [:invalid_zip_payload_extent | warnings]}
    end
  end

  defp compare_headers(entry, local) do
    checks = [
      {entry.raw_name != local.raw_name and not local.flags.masked_local_header,
       :zip_local_name_mismatch},
      {entry.flags.raw != local.flags.raw, :zip_local_flags_mismatch},
      {entry.method_id != local.method_id, :zip_local_method_mismatch},
      {not size_match?(entry, local), :zip_local_size_or_crc_mismatch}
    ]

    for {true, warning} <- checks, do: warning
  end

  defp size_match?(_, %{flags: %{masked_local_header: true}}), do: true

  defp size_match?(entry, %{flags: %{data_descriptor: true}} = local) do
    Enum.all?([:size, :compressed_size, :crc32], &(local[&1] in [0, nil, entry[&1]]))
  end

  defp size_match?(entry, local),
    do: Enum.all?([:size, :compressed_size, :crc32], &(entry[&1] == local[&1]))

  defp descriptor(_, %{flags: %{data_descriptor: false}}, _, _, _), do: {nil, []}

  defp descriptor(file, entry, local, offset, limit) do
    expected64 = entry.zip64_sizes or local.zip64_sizes
    widths = if expected64, do: [64, 32], else: [32, 64]

    result =
      Enum.find_value(widths, fn width ->
        Enum.find_value([true, false], &read_descriptor(file, offset, limit, entry, width, &1))
      end)

    if result, do: {result, []}, else: {nil, [:invalid_zip_data_descriptor]}
  end

  defp read_descriptor(file, offset, limit, entry, width, signed) do
    prefix = if signed, do: 4, else: 0
    length = prefix + 4 + div(width, 8) * 2

    with true <- offset + length <= limit,
         bytes when is_binary(bytes) <- ZIPFields.slice(file, offset, length),
         body when is_binary(body) <- descriptor_body(bytes, signed),
         <<crc::little-32, compressed::little-size(width), size::little-size(width)>> <- body,
         true <- crc == entry.crc32 and compressed == entry.compressed_size and size == entry.size do
      %{
        offset: offset,
        length: length,
        signature: signed,
        zip64: width == 64,
        crc32: crc,
        compressed_size: compressed,
        size: size,
        matches_central: true
      }
    else
      _ -> nil
    end
  end

  defp descriptor_body(<<"PK", 7, 8, rest::binary>>, true), do: rest
  defp descriptor_body(data, false), do: data
  defp descriptor_body(_, _), do: nil
end
