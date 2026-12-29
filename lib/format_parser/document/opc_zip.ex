defmodule FormatParser.Document.OPCZIP do
  @moduledoc """
  Bounded, in-memory ZIP directory and selected part reader for OPC packages.
  Only stored and raw-DEFLATE entries are decoded; no filesystem extraction.
  """
  import Bitwise
  @entry_limit 8192
  @directory_limit 8 * 1024 * 1024
  @part_limit 8 * 1024 * 1024
  @total_limit 32 * 1024 * 1024
  @read_limit 2048

  @doc "Reads the final single-disk ZIP32 directory, without inflating entries."
  @spec open(binary()) :: {:ok, map()} | {:error, atom()}
  def open(file) do
    with {:ok, offset, size, count} <- directory(file),
         {:ok, entries} <- entries(binary_part(file, offset, size), count, %{}, offset) do
      {:ok,
       %{
         file: file,
         entries: entries,
         directory_offset: offset,
         budget: @total_limit,
         reads_remaining: @read_limit,
         warnings: []
       }}
    end
  end

  defp directory(file) do
    offset = max(0, byte_size(file) - 65_557)
    tail = binary_part(file, offset, byte_size(file) - offset)

    tail
    |> :binary.matches(<<80, 75, 5, 6>>)
    |> Enum.reverse()
    |> Enum.find_value({:error, :invalid_zip_directory}, fn {position, _} ->
      eocd(binary_part(tail, position, byte_size(tail) - position), offset + position)
    end)
  end

  defp eocd(
         <<80, 75, 5, 6, 0::little-16, 0::little-16, count::little-16, count::little-16,
           size::little-32, offset::little-32, comment::little-16, rest::binary>>,
         ending
       )
       when count <= @entry_limit and size <= @directory_limit and offset + size == ending and
              byte_size(rest) == comment,
       do: {:ok, offset, size, count}

  defp eocd(_, _), do: nil

  defp entries(<<>>, 0, acc, _), do: {:ok, acc}

  defp entries(
         <<80, 75, 1, 2, _made::little-16, _needed::little-16, flags::little-16,
           method::little-16, _time::little-16, _date::little-16, crc::little-32,
           compressed::little-32, size::little-32, n::little-16, e::little-16, c::little-16,
           disk::little-16, _internal::little-16, _external::little-32, offset::little-32,
           tail::binary>>,
         count,
         acc,
         limit
       )
       when count > 0 and n in 1..1024 and n + e + c <= byte_size(tail) and
              disk == 0 and offset < limit and size < 0xFFFFFFFF and compressed < 0xFFFFFFFF do
    <<name::binary-size(n), _::binary-size(e + c), rest::binary>> = tail

    with {:ok, key} <- key(name),
         false <- Map.has_key?(acc, key) do
      entry = %{
        name: :binary.copy(name),
        flags: flags,
        method: method,
        crc: crc,
        compressed_size: compressed,
        size: size,
        offset: offset
      }

      entries(rest, count - 1, Map.put(acc, key, entry), limit)
    else
      _ -> {:error, :unsafe_or_duplicate_zip_path}
    end
  end

  defp entries(_, _, _, _), do: {:error, :invalid_zip_entries}

  @doc "Normalizes a valid package path for case-insensitive lookup."
  @spec key(binary()) :: {:ok, binary()} | {:error, atom()}
  def key(name) when is_binary(name) and byte_size(name) in 1..1024 do
    parts = :binary.split(name, "/", [:global])

    if String.valid?(name) and not String.contains?(name, ["\\", <<0>>, ":"]) and
         safe_segments(parts), do: {:ok, String.downcase(name)}, else: {:error, :unsafe_path}
  end

  def key(_), do: {:error, :unsafe_path}
  defp safe_segments([""]), do: true
  defp safe_segments([part | rest]) when part not in ["", ".", ".."], do: safe_segments(rest)
  defp safe_segments([]), do: true
  defp safe_segments(_), do: false

  @doc "Returns a validated directory entry without reading content."
  @spec entry(map(), binary()) :: map() | nil
  def entry(state, name) do
    case key(name) do
      {:ok, k} -> state.entries[k]
      _ -> nil
    end
  end

  @doc "Checks the shared ODF/EPUB stored-first, exact-case mimetype member layout."
  @spec stored_mimetype_first?(map()) :: boolean()
  def stored_mimetype_first?(zip) do
    case {entry(zip, "mimetype"), zip.file} do
      {%{name: "mimetype", offset: 0, method: 0, flags: flags},
       <<80, 75, 3, 4, _::binary-size(22), 8::little-16, 0::little-16, "mimetype", _::binary>>} ->
        band(flags, 8) == 0

      _ ->
        false
    end
  end

  @doc "Reads a selected package part under shared and per-part decompression limits."
  @spec read(map(), binary()) :: {binary() | nil, map()}
  def read(state, name) do
    case entry(state, name) do
      nil -> {nil, state}
      entry -> read_entry(state, entry)
    end
  end

  defp read_entry(%{reads_remaining: 0} = state, entry),
    do: {nil, warn(state, {entry.name, :zip_read_limit})}

  defp read_entry(state, entry) do
    state = %{state | reads_remaining: state.reads_remaining - 1}
    cost = max(64, max(entry.size, entry.compressed_size))

    if cost <= @part_limit and cost <= state.budget do
      state = %{state | budget: state.budget - cost}

      case payload(state, entry) do
        {:ok, data} -> {data, state}
        {:error, reason} -> {nil, warn(state, {entry.name, reason})}
      end
    else
      {nil, warn(state, {entry.name, :zip_part_limit})}
    end
  end

  defp payload(%{file: file, directory_offset: limit}, entry) do
    with {:ok, bytes} <- local(file, entry, limit),
         {:ok, data} <- inflate(entry.method, bytes, entry.size),
         true <- byte_size(data) == entry.size and :erlang.crc32(data) == entry.crc do
      {:ok, data}
    else
      _ -> {:error, :invalid_zip_part}
    end
  end

  defp local(file, entry, limit) do
    rest = binary_part(file, entry.offset, limit - entry.offset)

    case rest do
      <<80, 75, 3, 4, _needed::little-16, flags::little-16, method::little-16, _time::little-16,
        _date::little-16, crc::little-32, csize::little-32, size::little-32, n::little-16,
        e::little-16, tail::binary>>
      when method == entry.method and flags == entry.flags and (flags &&& 0x2041) == 0 and
             n + e + entry.compressed_size <= byte_size(tail) ->
        <<name::binary-size(n), _::binary-size(e), bytes::binary-size(entry.compressed_size),
          _::binary>> = tail

        if name == entry.name and valid_sizes(flags, crc, csize, size, entry), do: {:ok, bytes}

      _ ->
        nil
    end
  end

  defp valid_sizes(flags, _, _, _, _) when (flags &&& 8) != 0, do: true

  defp valid_sizes(_, crc, csize, size, entry),
    do: crc == entry.crc and csize == entry.compressed_size and size == entry.size

  defp inflate(0, data, _), do: {:ok, data}

  defp inflate(8, data, size) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, -15)
      value = batches(z, data, [], 0, size)
      if match?({:ok, _}, value), do: :zlib.inflateEnd(z)
      value
    catch
      _, _ -> :error
    after
      :zlib.close(z)
    end
  end

  defp inflate(_, _, _), do: :error

  defp batches(z, data, acc, count, limit) do
    {status, out} = :zlib.safeInflate(z, data)
    next = count + IO.iodata_length(out)

    cond do
      next > limit -> :error
      status == :finished -> {:ok, IO.iodata_to_binary(Enum.reverse([out | acc]))}
      next == count and data == <<>> -> :error
      true -> batches(z, <<>>, [out | acc], next, limit)
    end
  end

  @doc "Adds a bounded diagnostic."
  @spec warn(map(), term()) :: map()
  def warn(state, warning), do: %{state | warnings: Enum.take([warning | state.warnings], 128)}
end
