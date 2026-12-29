defmodule FormatParser.Data.SQLiteRecord do
  @moduledoc """
  Bounded SQLite varints and sqlite_schema records (SQLite fileformat2).

  Only the five sqlite_schema columns are interpreted here. SQL definitions
  are validated as encoded text and classified by their leading CREATE
  keywords, but never returned, executed, or interpreted as application data.
  """

  import Bitwise

  @max_payload 1024 * 1024
  @max_name 4096
  @max_page 0xFFFFFFFE

  @doc "Read a SQLite 1–9 byte varint as an unsigned 64-bit value and return the next offset."
  @spec read_varint(binary(), non_neg_integer()) ::
          {:ok, non_neg_integer(), non_neg_integer()} | {:error, atom()}
  def read_varint(bytes, offset) when is_binary(bytes) and is_integer(offset) and offset >= 0,
    do: varint(bytes, offset, 0, 0)

  def read_varint(_, _), do: {:error, :sqlite_varint_offset}

  defp varint(bytes, offset, _, _) when offset >= byte_size(bytes),
    do: {:error, :sqlite_varint_truncated}

  # Unlike the first eight bytes, the ninth uses all eight value bits.
  defp varint(bytes, offset, 8, acc),
    do: {:ok, (acc <<< 8) + :binary.at(bytes, offset), offset + 1}

  defp varint(bytes, offset, count, acc) do
    byte = :binary.at(bytes, offset)
    value = (acc <<< 7) + band(byte, 127)

    if band(byte, 128) == 0,
      do: {:ok, value, offset + 1},
      else: varint(bytes, offset + 1, count + 1, value)
  end

  @doc "Decode exactly one sqlite_schema record, omitting the SQL definition text."
  @spec decode_schema(binary(), atom() | pos_integer() | tuple()) ::
          {:ok, map()} | {:error, atom()}
  def decode_schema(payload, encoding)
      when is_binary(payload) and byte_size(payload) <= @max_payload do
    with {:ok, charset} <- charset(encoding),
         {:ok, serials, body} <- record_header(payload),
         {:ok, columns} <- column_slices(serials, body, []) do
      schema_fields(columns, charset)
    end
  end

  def decode_schema(_, _), do: {:error, :sqlite_schema_payload_limit}

  defp charset(encoding) when encoding in [:utf8, :utf_8, 1], do: {:ok, :utf8}

  defp charset(encoding) when encoding in [:utf16le, :utf16_le, {:utf16, :little}, 2],
    do: {:ok, {:utf16, :little}}

  defp charset(encoding) when encoding in [:utf16be, :utf16_be, {:utf16, :big}, 3],
    do: {:ok, {:utf16, :big}}

  defp charset(_), do: {:error, :sqlite_schema_encoding}

  defp record_header(payload) do
    with {:ok, size, offset} <- read_varint(payload, 0),
         true <- size >= offset + 5 and size <= byte_size(payload),
         header = binary_part(payload, 0, size),
         {:ok, serials, ^size} <- serials(header, offset, 5, []) do
      {:ok, serials, binary_part(payload, size, byte_size(payload) - size)}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :sqlite_record_header}
    end
  end

  defp serials(_, offset, 0, acc), do: {:ok, Enum.reverse(acc), offset}

  defp serials(header, offset, remaining, acc) do
    with {:ok, code, next} <- read_varint(header, offset),
         {:ok, type, length} <- serial(code) do
      serials(header, next, remaining - 1, [{type, length} | acc])
    end
  end

  defp serial(0), do: {:ok, :null, 0}
  defp serial(code) when code in 1..6, do: {:ok, :integer, elem({1, 2, 3, 4, 6, 8}, code - 1)}
  defp serial(7), do: {:ok, :real, 8}
  defp serial(8), do: {:ok, :zero, 0}
  defp serial(9), do: {:ok, :one, 0}
  defp serial(code) when code in [10, 11], do: {:error, :sqlite_serial_type}
  defp serial(code) when code >= 12 and band(code, 1) == 0, do: {:ok, :blob, div(code - 12, 2)}
  defp serial(code) when code >= 13, do: {:ok, :text, div(code - 13, 2)}

  defp column_slices([], <<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp column_slices([{type, size} | serials], body, acc) when size <= byte_size(body) do
    value = binary_part(body, 0, size)
    tail = binary_part(body, size, byte_size(body) - size)
    column_slices(serials, tail, [{type, value} | acc])
  end

  defp column_slices(_, _, _), do: {:error, :sqlite_record_length}

  defp schema_fields([type, name, table, root, sql], encoding) do
    with {:ok, type} <- type_name(type, encoding),
         {:ok, name} <- schema_text(name, encoding, @max_name),
         {:ok, table} <- schema_text(table, encoding, @max_name),
         :ok <- table_name(type, name, table),
         {:ok, root} <- root_page(root, type),
         {:ok, sql} <- sql_metadata(sql, encoding, type) do
      {:ok,
       Map.merge(sql, %{
         type: type,
         name: name,
         table_name: table,
         root_page: root,
         internal: String.starts_with?(String.downcase(name), "sqlite_")
       })}
    end
  end

  defp type_name(column, encoding) do
    with {:ok, type} <- schema_text(column, encoding, 16) do
      case type do
        "table" -> {:ok, :table}
        "index" -> {:ok, :index}
        "view" -> {:ok, :view}
        "trigger" -> {:ok, :trigger}
        _ -> {:error, :sqlite_schema_invalid_type}
      end
    end
  end

  defp table_name(type, name, table) when type in [:table, :view] and name != table,
    do: {:error, :sqlite_schema_invalid_table_name}

  defp table_name(_, _, _), do: :ok

  defp schema_text({:text, bytes}, encoding, limit) when byte_size(bytes) <= limit do
    case text(bytes, encoding) do
      {:ok, value} when byte_size(value) <= limit -> {:ok, value}
      {:ok, _} -> {:error, :sqlite_schema_text_limit}
      error -> error
    end
  end

  defp schema_text({:text, _}, _, _), do: {:error, :sqlite_schema_text_limit}
  defp schema_text(_, _, _), do: {:error, :sqlite_schema_field_type}

  defp text(bytes, :utf8) do
    if String.valid?(bytes) and :binary.match(bytes, <<0>>) == :nomatch,
      do: {:ok, :binary.copy(bytes)},
      else: {:error, :sqlite_schema_invalid_text}
  end

  defp text(bytes, {:utf16, _} = encoding) when rem(byte_size(bytes), 2) == 0 do
    case :unicode.characters_to_binary(bytes, encoding, :utf8) do
      value when is_binary(value) ->
        if :binary.match(value, <<0>>) == :nomatch,
          do: {:ok, value},
          else: {:error, :sqlite_schema_invalid_text}

      _ ->
        {:error, :sqlite_schema_invalid_text}
    end
  end

  defp text(_, _), do: {:error, :sqlite_schema_invalid_text}

  defp root_page(column, type) do
    with {:ok, root} <- integer(column),
         true <- valid_root?(root, type) do
      {:ok, root}
    else
      _ -> {:error, :sqlite_schema_invalid_rootpage}
    end
  end

  defp integer({:null, <<>>}), do: {:ok, nil}
  defp integer({:zero, <<>>}), do: {:ok, 0}
  defp integer({:one, <<>>}), do: {:ok, 1}

  defp integer({:integer, bytes}) do
    bits = bit_size(bytes)
    <<value::signed-big-integer-size(^bits)>> = bytes
    {:ok, value}
  end

  defp integer(_), do: :error

  defp valid_root?(root, type) when root in [0, nil] and type in [:table, :view, :trigger],
    do: true

  defp valid_root?(root, type)
       when is_integer(root) and root in 2..@max_page and type in [:table, :index],
       do: true

  defp valid_root?(_, _), do: false

  defp sql_metadata({:null, <<>>}, _, :index),
    do: {:ok, %{sql_present: false, sql_bytes: 0, ddl_kind: nil}}

  defp sql_metadata({:text, bytes}, encoding, _) do
    # The full conversion is bounded by the record cap; only the byte length
    # and a classification of initial CREATE keywords survive this function.
    with {:ok, sql} <- text(bytes, encoding) do
      {:ok, %{sql_present: true, sql_bytes: byte_size(bytes), ddl_kind: ddl_kind(sql)}}
    end
  end

  defp sql_metadata(_, _, _), do: {:error, :sqlite_schema_field_type}

  defp ddl_kind(sql) do
    prefix = binary_part(sql, 0, min(128, byte_size(sql)))

    case Regex.run(
           ~r/\A\s*CREATE\s+(VIRTUAL\s+TABLE|UNIQUE\s+INDEX|TABLE|INDEX|VIEW|TRIGGER)\b/i,
           prefix,
           capture: :all_but_first
         ) do
      [kind] -> classify_ddl(String.split(String.upcase(kind)))
      _ -> :unknown
    end
  end

  defp classify_ddl(["TABLE"]), do: :table
  defp classify_ddl(["VIRTUAL", "TABLE"]), do: :virtual_table
  defp classify_ddl(["INDEX"]), do: :index
  defp classify_ddl(["UNIQUE", "INDEX"]), do: :unique_index
  defp classify_ddl(["VIEW"]), do: :view
  defp classify_ddl(["TRIGGER"]), do: :trigger
end
