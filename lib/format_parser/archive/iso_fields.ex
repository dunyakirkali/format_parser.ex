defmodule FormatParser.Archive.ISOFields do
  @moduledoc "ISO 9660 both-endian integers, identifiers, times and bounded extent primitives."
  import Bitwise
  alias FormatParser.Archive.ZIPFields

  @doc "Reads an ISO both-endian 16-bit value only if both copies agree."
  @spec both16(binary()) :: {:ok, non_neg_integer()} | :error
  def both16(<<value::little-16, value::big-16>>), do: {:ok, value}
  def both16(_), do: :error

  @doc "Reads an ISO both-endian 32-bit value only if both copies agree."
  @spec both32(binary()) :: {:ok, non_neg_integer()} | :error
  def both32(<<value::little-32, value::big-32>>), do: {:ok, value}
  def both32(_), do: :error

  @doc "Decodes a padded descriptor text field in its declared character set."
  @spec text(binary(), atom()) :: binary()
  def text(bytes, :joliet) do
    size = div(byte_size(bytes), 2) * 2

    case :unicode.characters_to_binary(binary_part(bytes, 0, size), {:utf16, :big}, :utf8) do
      value when is_binary(value) -> trim(value)
      _ -> ""
    end
  end

  def text(bytes, _) do
    value =
      if String.valid?(bytes),
        do: :binary.copy(bytes),
        else: :unicode.characters_to_binary(bytes, :latin1, :utf8)

    trim(value)
  end

  defp trim(value), do: value |> String.trim_trailing(<<0>>) |> String.trim_trailing(" ")

  @doc "Decodes a directory identifier and preserves the exact decoded versioned name."
  @spec identifier(binary(), atom(), boolean()) :: {:ok, map()} | :error
  def identifier(<<0>>, _, _),
    do: {:ok, %{identifier: ".", name: ".", version: nil, special: :self}}

  def identifier(<<1>>, _, _),
    do: {:ok, %{identifier: "..", name: "..", version: nil, special: :parent}}

  def identifier(bytes, encoding, directory) do
    with {:ok, value} <- raw_name(bytes, encoding) do
      {name, version} = if directory, do: {value, nil}, else: versioned(value)
      {:ok, %{identifier: value, name: name, version: version, special: nil}}
    end
  end

  defp raw_name(bytes, :joliet) when rem(byte_size(bytes), 2) == 0 do
    if Enum.any?(for(<<unit::big-16 <- bytes>>, do: unit), &(&1 in 0xD800..0xDFFF)) do
      :error
    else
      case :unicode.characters_to_binary(bytes, {:utf16, :big}, :utf8) do
        value when is_binary(value) and byte_size(value) > 0 -> {:ok, value}
        _ -> :error
      end
    end
  end

  defp raw_name(_, :joliet), do: :error

  defp raw_name(bytes, _) when byte_size(bytes) > 0 do
    {:ok,
     if(String.valid?(bytes),
       do: :binary.copy(bytes),
       else: :unicode.characters_to_binary(bytes, :latin1, :utf8)
     )}
  end

  defp raw_name(_, _), do: :error

  defp versioned(value) do
    case Regex.run(~r/^(.*);([0-9]{1,5})$/s, value) do
      [_, name, digits] -> {String.trim_trailing(name, "."), String.to_integer(digits)}
      _ -> {value, nil}
    end
  end

  @doc "Decodes ISO directory recording date/time with its signed quarter-hour timezone."
  @spec short_time(binary()) :: map() | nil
  def short_time(<<year, month, day, hour, minute, second, offset::signed-8>>),
    do: time(year + 1900, month, day, hour, minute, second, 0, offset)

  def short_time(_), do: nil

  @doc "Decodes ISO volume 17-byte date/time; an all-zero field is unspecified."
  @spec long_time(binary()) :: map() | nil
  def long_time(<<"0000000000000000", _>>), do: nil

  def long_time(
        <<year::binary-size(4), month::binary-size(2), day::binary-size(2), hour::binary-size(2),
          minute::binary-size(2), second::binary-size(2), hundredths::binary-size(2),
          offset::signed-8>>
      ) do
    case Enum.map([year, month, day, hour, minute, second, hundredths], &decimal/1) do
      [y, m, d, h, mi, s, hs]
      when is_integer(y) and is_integer(m) and is_integer(d) and is_integer(h) and is_integer(mi) and
             is_integer(s) and is_integer(hs) ->
        time(y, m, d, h, mi, s, hs, offset)

      _ ->
        nil
    end
  end

  def long_time(_), do: nil

  defp decimal(bytes) do
    case Integer.parse(bytes) do
      {value, ""} when value >= 0 -> value
      _ -> nil
    end
  end

  defp time(y, m, d, h, mi, s, hs, offset) when offset in -48..52 and hs in 0..99 do
    with {:ok, date} <- Date.new(y, m, d),
         {:ok, clock} <- Time.new(h, mi, s, {hs * 10_000, 2}),
         {:ok, local} <- NaiveDateTime.new(date, clock),
         {:ok, utc} <- DateTime.from_naive(local, "Etc/UTC") do
      timestamp =
        case DateTime.from_unix(
               DateTime.to_unix(utc, :microsecond) - offset * 900_000_000,
               :microsecond
             ) do
          {:ok, value} -> value
          _ -> nil
        end

      %{utc: timestamp, local: local, offset_minutes: offset * 15}
    else
      _ -> nil
    end
  end

  defp time(_, _, _, _, _, _, _, _), do: nil

  @doc "Describes an extent without reading its file content."
  @spec extent(map(), map(), non_neg_integer()) :: map()
  def extent(record, volume, file_size) do
    block = volume.logical_block_size
    start = (record.extent_lba + record.extended_attribute_blocks) * block
    blocks = div(record.data_length + block - 1, block)

    gap_blocks =
      if record.file_unit_size > 0 and blocks > 0,
        do: div(blocks - 1, record.file_unit_size) * record.interleave_gap_size,
        else: 0

    finish = start + record.data_length + gap_blocks * block
    local = record.volume_sequence_number == volume.volume_sequence_number
    limit = min(file_size, volume.volume_bytes)

    %{
      lba: record.extent_lba,
      extended_attribute_blocks: record.extended_attribute_blocks,
      data_offset: start,
      data_length: record.data_length,
      end_offset: finish,
      volume_sequence_number: record.volume_sequence_number,
      external_volume: !local,
      in_bounds: if(local, do: start <= limit and finish <= limit),
      file_unit_size: record.file_unit_size,
      interleave_gap_size: record.interleave_gap_size
    }
  end

  @doc "Reports lexical path and path-component risks without accessing filesystem paths."
  @spec path_issues(binary()) :: list()
  def path_issues(name) do
    ZIPFields.path_issues(name) ++
      if(String.contains?(name, "/"), do: [:iso_name_contains_separator], else: [])
  end
end
