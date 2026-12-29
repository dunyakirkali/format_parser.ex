defmodule FormatParser.Archive.TarPax do
  @moduledoc """
  Bounded POSIX pax extended-header and GNU sparse metadata reader.

  Records are length-delimited (embedded newlines in values are not record
  separators). Known textual metadata is retained only when bounded and valid
  UTF-8. Unknown values, including extended attribute and ACL payloads, remain
  opaque. The sparse reader validates map extents without reading file data,
  other than the GNU sparse 1.0 map preamble.
  """

  @max_pax_bytes 1024 * 1024
  @max_records 8192
  @max_key_bytes 256
  @max_value_bytes 16 * 1024
  @max_sparse_bytes 256 * 1024
  @max_extents 4096
  @max_number 0x7FFFFFFFFFFFFFFF

  @known ~w(path linkpath size uid gid uname gname atime mtime ctime charset hdrcharset comment
            devmajor devminor SCHILY.devmajor SCHILY.devminor SCHILY.dev SCHILY.ino SCHILY.nlink
            SCHILY.mode SCHILY.fflags SCHILY.filetype LIBARCHIVE.creationtime
            GNU.sparse.major GNU.sparse.minor GNU.sparse.name GNU.sparse.size GNU.sparse.realsize
            GNU.sparse.nblocks GNU.sparse.numblocks GNU.sparse.offset GNU.sparse.numbytes GNU.sparse.map)

  @doc "Parse one bounded pax metadata payload; preserve record order and last-wins values."
  @spec parse(binary()) :: {:ok, map()} | {:error, atom()}
  def parse(bytes) when is_binary(bytes) and byte_size(bytes) <= @max_pax_bytes,
    do: records(bytes, @max_records, [], %{}, [])

  def parse(_), do: {:error, :tar_pax_size_limit}

  defp records(<<>>, _, records, values, warnings) do
    {:ok, %{records: Enum.reverse(records), values: values, warnings: Enum.uniq(warnings)}}
  end

  defp records(_, 0, _, _, _), do: {:error, :tar_pax_record_limit}

  defp records(bytes, remaining, records, values, warnings) do
    with {:ok, record, tail} <- record(bytes) do
      values =
        if record.key in @known, do: Map.put(values, record.key, record.value), else: values

      warning =
        if record.key in @known and !record.retained, do: [:tar_pax_opaque_value], else: []

      records(tail, remaining - 1, [record | records], values, warning ++ warnings)
    end
  end

  defp record(bytes) do
    with {space, 1} when space > 0 <-
           :binary.match(bytes, " ", scope: {0, min(8, byte_size(bytes))}),
         {:ok, length} <- uint(binary_part(bytes, 0, space)),
         true <- length > space + 3 and length <= byte_size(bytes),
         true <- :binary.at(bytes, length - 1) == 10,
         body = binary_part(bytes, space + 1, length - space - 2),
         {equals, 1} when equals in 1..@max_key_bytes <- :binary.match(body, "="),
         key = binary_part(body, 0, equals),
         true <- valid_key?(key) do
      value = binary_part(body, equals + 1, byte_size(body) - equals - 1)
      info = descriptor(key, value, length)
      {:ok, info, binary_part(bytes, length, byte_size(bytes) - length)}
    else
      _ -> {:error, :tar_pax_invalid_record}
    end
  end

  defp valid_key?(key) do
    String.valid?(key) and Enum.all?(:binary.bin_to_list(key), &(&1 > 32 and &1 != 127))
  end

  defp descriptor(key, value, length) do
    limit = if key == "GNU.sparse.map", do: @max_sparse_bytes, else: @max_value_bytes
    retained = key in @known and byte_size(value) <= limit and String.valid?(value)

    %{
      key: :binary.copy(key),
      value: if(retained, do: :binary.copy(value)),
      retained: retained,
      value_length: byte_size(value),
      record_length: length,
      deleted: value == <<>>
    }
  end

  @doc "Decode a bounded nonnegative decimal integer."
  @spec uint(binary()) :: {:ok, non_neg_integer()} | :error
  def uint(bytes) when is_binary(bytes) and byte_size(bytes) in 1..19,
    do: decimal(bytes, 0)

  def uint(_), do: :error

  defp decimal(<<>>, value), do: {:ok, value}

  defp decimal(<<digit, rest::binary>>, value) when digit in ?0..?9 do
    next = value * 10 + digit - ?0
    if next <= @max_number, do: decimal(rest, next), else: :error
  end

  defp decimal(_, _), do: :error

  @doc "Read signed fractional POSIX epoch seconds, preserving nanosecond precision and sign."
  @spec timestamp(binary()) :: {:ok, map()} | :error
  def timestamp(bytes) when is_binary(bytes) and byte_size(bytes) in 1..128 do
    {negative, magnitude} = sign(bytes)

    with {:ok, whole, fraction} <- timestamp_parts(magnitude),
         {:ok, nanos, digits} <- fraction(fraction) do
      {seconds, nanoseconds} = epoch(whole, rounded_nanos(nanos, fraction, negative), negative)

      {:ok,
       %{
         seconds: seconds,
         nanoseconds: nanoseconds,
         precision_digits: digits,
         fraction_truncated: digits > 9,
         datetime: datetime(seconds, nanoseconds)
       }}
    end
  end

  def timestamp(_), do: :error

  defp sign(<<"-", bytes::binary>>), do: {true, bytes}
  defp sign(<<"+", bytes::binary>>), do: {false, bytes}
  defp sign(bytes), do: {false, bytes}

  defp timestamp_parts(bytes) do
    case :binary.split(bytes, ".") do
      [integer, fraction] when byte_size(fraction) > 0 ->
        with {:ok, whole} <- uint(integer), do: {:ok, whole, fraction}

      [integer] ->
        with {:ok, whole} <- uint(integer), do: {:ok, whole, <<>>}

      _ ->
        :error
    end
  end

  defp fraction(<<>>), do: {:ok, 0, 0}

  defp fraction(bytes) do
    if Enum.all?(:binary.bin_to_list(bytes), &(&1 in ?0..?9)) do
      digits = byte_size(bytes)
      prefix = binary_part(bytes, 0, min(digits, 9))
      {:ok, integer} = uint(prefix)
      {:ok, integer * Integer.pow(10, max(9 - digits, 0)), digits}
    else
      :error
    end
  end

  # Floor negative timestamps to a nanosecond when sub-nanosecond digits exist.
  defp rounded_nanos(nanos, fraction, true) when byte_size(fraction) > 9 do
    tail = binary_part(fraction, 9, byte_size(fraction) - 9)
    if Enum.any?(:binary.bin_to_list(tail), &(&1 != ?0)), do: nanos + 1, else: nanos
  end

  defp rounded_nanos(nanos, _, _), do: nanos

  defp epoch(whole, 0, true), do: {-whole, 0}
  defp epoch(whole, nanos, true), do: {-whole - 1, 1_000_000_000 - nanos}
  defp epoch(whole, nanos, false), do: {whole, nanos}

  defp datetime(seconds, nanoseconds) do
    case DateTime.from_unix(seconds * 1_000_000 + div(nanoseconds, 1000), :microsecond) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  @doc """
  Decode GNU pax sparse 0.0, 0.1 or 1.0 metadata. The archived size is the
  physical member extent including the padded sparse 1.0 map preamble, if any.
  """
  @spec sparse(map(), binary(), non_neg_integer()) :: :none | {:ok, map()} | {:error, atom()}
  def sparse(%{values: values, records: records}, payload, archived_size)
      when is_binary(payload) and is_integer(archived_size) and archived_size >= 0 do
    case sparse_version(values) do
      :none -> :none
      {:ok, {1, 0}} -> sparse_preamble(values, payload, archived_size)
      {:ok, version} -> sparse_records(values, records, archived_size, version)
      error -> error
    end
  end

  def sparse(_, _, _), do: {:error, :tar_sparse_invalid_map}

  defp sparse_version(values) do
    if Map.has_key?(values, "GNU.sparse.major") or Map.has_key?(values, "GNU.sparse.minor") do
      explicit_version(values)
    else
      inferred_version(values)
    end
  end

  defp explicit_version(values) do
    with {:ok, major} <- uint(Map.get(values, "GNU.sparse.major")),
         {:ok, minor} <- uint(Map.get(values, "GNU.sparse.minor")),
         version when version in [{0, 0}, {0, 1}, {1, 0}] <- {major, minor} do
      {:ok, version}
    else
      _ -> {:error, :tar_sparse_unsupported_version}
    end
  end

  defp inferred_version(values) do
    cond do
      Map.has_key?(values, "GNU.sparse.map") -> {:ok, {0, 1}}
      Enum.any?(Map.keys(values), &String.starts_with?(&1, "GNU.sparse.")) -> {:ok, {0, 0}}
      true -> :none
    end
  end

  defp sparse_records(values, records, archived_size, version) do
    with {:ok, logical_size} <- uint(Map.get(values, "GNU.sparse.size")),
         {:ok, count} <- declared_count(values),
         {:ok, extents} <- sparse_extents(version, values, records, count),
         {:ok, result} <- validate_extents(extents, logical_size, archived_size) do
      {:ok, Map.merge(result, %{version: version, map_bytes: 0})}
    else
      :error -> {:error, :tar_sparse_invalid_map}
      error -> error
    end
  end

  defp declared_count(values) do
    first = Map.get(values, "GNU.sparse.nblocks")
    second = Map.get(values, "GNU.sparse.numblocks")

    with {:ok, count} <- uint(first || second),
         true <- is_nil(first) or is_nil(second) or uint(second) == {:ok, count} do
      if count <= @max_extents, do: {:ok, count}, else: {:error, :tar_sparse_extent_limit}
    else
      _ -> {:error, :tar_sparse_invalid_map}
    end
  end

  defp sparse_extents({0, 0}, _, records, count) do
    pairs =
      Enum.filter(records, &(&1.key in ["GNU.sparse.offset", "GNU.sparse.numbytes"]))

    record_pairs(pairs, count, [])
  end

  defp sparse_extents({0, 1}, values, _, count),
    do: csv_pairs(Map.get(values, "GNU.sparse.map"), count, [])

  defp record_pairs([], 0, acc), do: {:ok, Enum.reverse(acc)}

  defp record_pairs(
         [
           %{key: "GNU.sparse.offset", value: offset},
           %{key: "GNU.sparse.numbytes", value: length} | rest
         ],
         count,
         acc
       )
       when count > 0 do
    with {:ok, offset} <- uint(offset),
         {:ok, length} <- uint(length) do
      record_pairs(rest, count - 1, [%{offset: offset, size: length} | acc])
    end
  end

  defp record_pairs(_, _, _), do: {:error, :tar_sparse_invalid_map}

  defp csv_pairs(:end, 0, acc), do: {:ok, Enum.reverse(acc)}
  defp csv_pairs(<<>>, 0, []), do: {:ok, []}

  defp csv_pairs(bytes, count, acc) when is_binary(bytes) and count > 0 do
    with {:ok, offset, rest} when is_binary(rest) <- csv_number(bytes),
         {:ok, length, tail} <- csv_number(rest) do
      csv_pairs(tail, count - 1, [%{offset: offset, size: length} | acc])
    else
      _ -> {:error, :tar_sparse_invalid_map}
    end
  end

  defp csv_pairs(_, _, _), do: {:error, :tar_sparse_invalid_map}

  defp csv_number(bytes) do
    case :binary.match(bytes, ",", scope: {0, min(20, byte_size(bytes))}) do
      {position, 1} ->
        with {:ok, number} <- uint(binary_part(bytes, 0, position)),
             do: {:ok, number, binary_part(bytes, position + 1, byte_size(bytes) - position - 1)}

      :nomatch ->
        with {:ok, number} <- uint(bytes), do: {:ok, number, :end}
    end
  end

  defp sparse_preamble(values, payload, archived_size) do
    prefix =
      binary_part(payload, 0, min(min(archived_size, byte_size(payload)), @max_sparse_bytes))

    with {:ok, logical_size} <- uint(Map.get(values, "GNU.sparse.realsize")),
         {:ok, count, rest} <- number_line(prefix),
         :ok <- extent_count(count),
         {:ok, extents, tail} <- preamble_pairs(rest, count, []),
         {:ok, map_bytes} <- padded_map(prefix, tail),
         {:ok, result} <- validate_extents(extents, logical_size, archived_size - map_bytes) do
      {:ok, Map.merge(result, %{version: {1, 0}, map_bytes: map_bytes})}
    else
      :error -> {:error, :tar_sparse_invalid_map}
      error -> error
    end
  end

  defp extent_count(count) when count <= @max_extents, do: :ok
  defp extent_count(_), do: {:error, :tar_sparse_extent_limit}

  defp number_line(bytes) do
    with {position, 1} <- :binary.match(bytes, "\n", scope: {0, min(20, byte_size(bytes))}),
         {:ok, number} <- uint(binary_part(bytes, 0, position)) do
      {:ok, number, binary_part(bytes, position + 1, byte_size(bytes) - position - 1)}
    else
      _ -> :error
    end
  end

  defp preamble_pairs(bytes, 0, acc), do: {:ok, Enum.reverse(acc), bytes}

  defp preamble_pairs(bytes, count, acc) do
    with {:ok, offset, rest} <- number_line(bytes),
         {:ok, length, tail} <- number_line(rest) do
      preamble_pairs(tail, count - 1, [%{offset: offset, size: length} | acc])
    end
  end

  defp padded_map(prefix, tail) do
    consumed = byte_size(prefix) - byte_size(tail)
    map_bytes = div(consumed + 511, 512) * 512
    padding = map_bytes - consumed

    if byte_size(tail) >= padding and
         binary_part(tail, 0, padding) == :binary.copy(<<0>>, padding) do
      {:ok, map_bytes}
    else
      {:error, :tar_sparse_invalid_padding}
    end
  end

  @doc "Validate bounded ordered sparse extents against declared logical and stored sizes."
  @spec validate_extents(list(), non_neg_integer(), non_neg_integer()) ::
          {:ok, map()} | {:error, atom()}
  def validate_extents(extents, logical_size, stored_size)
      when is_list(extents) and is_integer(logical_size) and logical_size in 0..@max_number and
             is_integer(stored_size) and stored_size in 0..@max_number do
    with {:ok, extents, actual, count} <- validate(extents, logical_size, 0, 0, 0, []),
         true <- actual == stored_size do
      {:ok,
       %{
         logical_size: logical_size,
         stored_size: stored_size,
         extent_count: count,
         extents: extents
       }}
    else
      false -> {:error, :tar_sparse_stored_size_mismatch}
      error -> error
    end
  end

  def validate_extents(_, _, _), do: {:error, :tar_sparse_invalid_map}

  defp validate([], _, _, total, count, acc), do: {:ok, Enum.reverse(acc), total, count}

  defp validate(_, _, _, _, count, _) when count >= @max_extents,
    do: {:error, :tar_sparse_extent_limit}

  defp validate([{offset, size} | rest], logical, previous, total, count, acc),
    do: validate([%{offset: offset, size: size} | rest], logical, previous, total, count, acc)

  defp validate([%{offset: offset, size: size} | rest], logical, previous, total, count, acc)
       when is_integer(offset) and is_integer(size) and offset >= previous and size >= 0 and
              offset + size <= logical do
    result = %{offset: offset, size: size}
    validate(rest, logical, offset + size, total + size, count + 1, [result | acc])
  end

  defp validate(_, _, _, _, _, _), do: {:error, :tar_sparse_invalid_extent}
end
