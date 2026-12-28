defmodule FormatParser.Archive.ZIPExtras do
  @moduledoc """
  Bounded ZIP extra-field inventory and selected scalar metadata.
  Unknown fields and encryption/certificate payloads are never returned.
  """
  import Bitwise
  alias FormatParser.Archive.ZIPFields
  @max_fields 128

  @doc "Reads extra field descriptors and selected metadata, resolving required ZIP64 fields."
  @spec parse(binary(), map(), :central | :local, non_neg_integer()) :: {map(), list()}
  def parse(bytes, required, context, budget) do
    {state, warnings} =
      fields(
        bytes,
        %{fields: [], values: %{}, seen: %{}},
        min(@max_fields, budget),
        required,
        context,
        []
      )

    values = state.values

    warning =
      if required != %{} and not Map.has_key?(values, :zip64),
        do: [:missing_zip64_extra],
        else: []

    {Map.put(values, :fields, Enum.reverse(state.fields)), Enum.reverse(warnings) ++ warning}
  end

  defp fields(<<>>, state, _, _, _, warnings), do: {state, warnings}
  defp fields(_, state, 0, _, _, warnings), do: {state, [:zip_extra_field_limit | warnings]}

  defp fields(
         <<id::little-16, n::little-16, tail::binary>>,
         state,
         count,
         required,
         context,
         warnings
       )
       when byte_size(tail) >= n do
    <<data::binary-size(n), rest::binary>> = tail
    descriptor = %{id: id, length: n, type: type(id)}
    duplicate = Map.has_key?(state.seen, id)

    {values, issue} =
      if duplicate,
        do: {state.values, {:duplicate_zip_extra, id}},
        else: decode(id, data, required, context, state.values)

    warnings = if issue, do: [issue | warnings], else: warnings

    next = %{
      fields: [descriptor | state.fields],
      values: values,
      seen: Map.put(state.seen, id, true)
    }

    fields(rest, next, count - 1, required, context, warnings)
  end

  defp fields(_, state, _, _, _, warnings), do: {state, [:truncated_zip_extra_field | warnings]}

  defp type(id) do
    Map.get(
      %{
        1 => :zip64,
        0x000A => :ntfs,
        0x000D => :pkware_unix,
        0x0017 => :strong_encryption,
        0x5455 => :extended_timestamp,
        0x5855 => :infozip_unix,
        0x6375 => :unicode_comment,
        0x7075 => :unicode_path,
        0x7875 => :unix_uid_gid,
        0x9901 => :aes,
        0x0014 => :certificate_store,
        0x0015 => :certificate_id,
        0x0016 => :central_certificate_id,
        0x0019 => :encryption_recipient_list
      },
      id,
      :unknown
    )
  end

  defp decode(1, bytes, required, _, values) do
    keys =
      for key <- [:size, :compressed_size, :local_offset, :disk_start],
          Map.has_key?(required, key),
          do: key

    case zip64(bytes, keys, %{}) do
      {:ok, result} -> {Map.put(values, :zip64, result), nil}
      :error -> {values, :invalid_zip64_extra}
    end
  end

  defp decode(0x5455, <<flags, times::binary>>, _, context, values) do
    keys =
      if context == :central,
        do: [{1, :modified}],
        else: [{1, :modified}, {2, :accessed}, {4, :created}]

    keys = for {bit, key} <- keys, band(flags, bit) != 0, do: key

    case unix_times(times, keys, %{}) do
      {:ok, result} -> {Map.put(values, :extended_timestamps, result), nil}
      :error -> {values, :invalid_zip_extended_timestamp}
    end
  end

  defp decode(0x000A, <<_reserved::little-32, data::binary>>, _, _, values) do
    case ntfs(data, 32) do
      {:ok, result} -> {Map.put(values, :ntfs_timestamps, result), nil}
      :error -> {values, :invalid_zip_ntfs_extra}
    end
  end

  defp decode(
         id,
         <<access::little-signed-32, modified::little-signed-32, tail::binary>>,
         _,
         _,
         values
       )
       when id in [0x000D, 0x5855] do
    result = %{accessed: ZIPFields.unix_time(access), modified: ZIPFields.unix_time(modified)}

    result =
      case tail do
        <<uid::little-16, gid::little-16, _::binary>> -> Map.merge(result, %{uid: uid, gid: gid})
        _ -> result
      end

    key = if id == 0x000D, do: :pkware_unix, else: :infozip_unix
    {Map.put(values, key, result), nil}
  end

  defp decode(0x7875, <<1, n, data::binary>>, _, _, values) when n in 1..8 do
    case data do
      <<uid::little-size(n * 8), m, gid::little-size(m * 8)>> when m in 1..8 ->
        {Map.put(values, :unix_uid_gid, %{uid: uid, gid: gid}), nil}

      _ ->
        {values, :invalid_zip_uid_gid}
    end
  end

  defp decode(id, <<1, crc::little-32, text::binary>>, _, _, values)
       when id in [0x6375, 0x7075] do
    if String.valid?(text) do
      key = if id == 0x7075, do: :unicode_path, else: :unicode_comment
      {Map.put(values, key, %{crc32: crc, text: :binary.copy(text)}), nil}
    else
      {values, {:invalid_zip_unicode_extra, id}}
    end
  end

  defp decode(0x9901, <<version::little-16, "AE", strength, method::little-16>>, _, _, values)
       when version in [1, 2] and strength in 1..3 do
    {Map.put(values, :aes, %{
       version: version,
       strength_bits: Enum.at([128, 192, 256], strength - 1),
       actual_method_id: method,
       actual_method: ZIPFields.method(method)
     }), nil}
  end

  defp decode(id, _, _, _, values)
       when id in [0x5455, 0x000A, 0x000D, 0x5855, 0x7875, 0x6375, 0x7075, 0x9901],
       do: {values, {:invalid_zip_extra, id}}

  defp decode(_, _, _, _, values), do: {values, nil}

  defp zip64(_, [], values), do: {:ok, values}

  defp zip64(<<n::little-32, rest::binary>>, [:disk_start | keys], values),
    do: zip64(rest, keys, Map.put(values, :disk_start, n))

  defp zip64(<<n::little-64, rest::binary>>, [key | keys], values),
    do: zip64(rest, keys, Map.put(values, key, n))

  defp zip64(_, _, _), do: :error

  defp unix_times(_, [], values), do: {:ok, values}

  defp unix_times(<<n::little-signed-32, rest::binary>>, [key | keys], values),
    do: unix_times(rest, keys, Map.put(values, key, ZIPFields.unix_time(n)))

  defp unix_times(_, _, _), do: :error

  defp ntfs(<<>>, _), do: {:ok, %{}}
  defp ntfs(_, 0), do: :error

  defp ntfs(
         <<1::little-16, 24::little-16, m::little-64, a::little-64, c::little-64, _::binary>>,
         _
       ),
       do:
         {:ok,
          %{
            modified: ZIPFields.filetime(m),
            accessed: ZIPFields.filetime(a),
            created: ZIPFields.filetime(c)
          }}

  defp ntfs(<<_::little-16, n::little-16, rest::binary>>, count) when n <= byte_size(rest),
    do: ntfs(binary_part(rest, n, byte_size(rest) - n), count - 1)

  defp ntfs(_, _), do: :error

  @doc "Resolves a legacy/UTF-8 field and CRC-validated Unicode extra without retaining raw bytes."
  @spec unicode_text(binary(), boolean(), map() | nil) :: {binary(), atom(), list()}
  def unicode_text(raw, utf8, extra) do
    {text, encoding, warnings} = ZIPFields.text(raw, utf8)

    case extra do
      %{crc32: crc, text: value} ->
        if :erlang.crc32(raw) == crc,
          do: choose_unicode(text, encoding, warnings, value),
          else: {text, encoding, [:zip_unicode_extra_crc_mismatch | warnings]}

      _ ->
        {text, encoding, warnings}
    end
  end

  defp choose_unicode(text, :utf8, warnings, value) do
    issues = if text != value, do: [:zip_unicode_extra_conflict | warnings], else: warnings
    {text, :utf8, issues}
  end

  defp choose_unicode(_, _, warnings, value), do: {value, :unicode_extra, warnings}
end
