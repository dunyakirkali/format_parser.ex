defmodule FormatParser.Archive.RAR5Extras do
  @moduledoc "Bounded RAR5 optional field descriptors; never follows references or decrypts."
  import Bitwise
  alias FormatParser.Archive.{RARFields, ZIPFields}
  import RARFields, only: [vint: 1, optional: 3, flag?: 2, string: 1, take: 2]

  @doc "Reads up to 128 extra records from one checksum-validated header."
  @spec parse(binary(), atom()) :: {list(), list()}
  def parse(bytes, type), do: records(bytes, type, 128, [])
  defp records(<<>>, _, _, acc), do: {Enum.reverse(acc), []}
  defp records(_, _, 0, acc), do: {Enum.reverse(acc), [:rar_extra_limit]}

  defp records(bytes, type, left, acc) do
    with {:ok, size, rest} when size > 0 <- vint(bytes),
         {:ok, record, tail} <- take(rest, size),
         {:ok, id, fields} <- vint(record) do
      info = %{id: id, size: size, details: decode(type, id, fields)}
      records(tail, type, left - 1, [info | acc])
    else
      _ -> {Enum.reverse(acc), [:invalid_rar_extra]}
    end
  end

  defp decode(:main, 1, bytes) do
    with {:ok, flags, rest} <- vint(bytes),
         {:ok, quick, rest} <- optional(rest, flags, 1),
         {:ok, recovery, _} <- optional(rest, flags, 2) do
      %{kind: :locator, flags: flags, quick_open_offset: quick, recovery_offset: recovery}
    else
      _ -> %{kind: :invalid}
    end
  end

  defp decode(:main, 2, bytes), do: original(bytes)
  defp decode(type, id, bytes) when type in [:file, :service], do: file_extra(id, bytes)
  defp decode(_, _, _), do: %{kind: :unknown}

  defp original(bytes) do
    with {:ok, flags, rest} <- vint(bytes),
         {:ok, name, rest} <- optional_name(rest, flags),
         {:ok, timestamp, _} <- original_time(rest, flags) do
      %{kind: :original_archive, flags: flags, name: original_name(name), created_at: timestamp}
    else
      _ -> %{kind: :invalid}
    end
  end

  defp original_name(nil), do: nil

  defp original_name(name) do
    case :binary.split(name, <<0>>) do
      ["" | _] -> nil
      [value | _] -> value
    end
  end

  defp optional_name(bytes, flags) when band(flags, 1) != 0, do: string(bytes)
  defp optional_name(bytes, _), do: {:ok, nil, bytes}
  defp original_time(bytes, flags) when band(flags, 2) == 0, do: {:ok, nil, bytes}

  defp original_time(<<time::little-64, rest::binary>>, flags) when band(flags, 12) == 12,
    do: {:ok, ZIPFields.unix_time(div(time, 1_000_000_000)), rest}

  defp original_time(<<time::little-32, rest::binary>>, flags) when band(flags, 4) != 0,
    do: {:ok, ZIPFields.unix_time(time), rest}

  defp original_time(<<time::little-64, rest::binary>>, _),
    do: {:ok, ZIPFields.filetime(time), rest}

  defp original_time(_, _), do: :error

  defp file_extra(1, bytes), do: encryption(bytes, true)

  defp file_extra(2, bytes) do
    case vint(bytes) do
      {:ok, 0, <<hash::binary-size(32)>>} ->
        %{
          kind: :hash,
          algorithm: :blake2sp,
          value: Base.encode16(hash, case: :lower),
          verified: false
        }

      {:ok, id, _} ->
        %{kind: :hash, algorithm_id: id, verified: false}

      _ ->
        %{kind: :invalid}
    end
  end

  defp file_extra(3, bytes), do: times(bytes)

  defp file_extra(4, bytes) do
    with {:ok, flags, rest} <- vint(bytes), {:ok, version, _} <- vint(rest) do
      %{kind: :file_version, flags: flags, version: version}
    else
      _ -> %{kind: :invalid}
    end
  end

  defp file_extra(5, bytes), do: redirect(bytes)
  defp file_extra(6, bytes), do: owner(bytes)
  defp file_extra(7, bytes), do: %{kind: :service_data, size: byte_size(bytes)}
  defp file_extra(_, _), do: %{kind: :unknown}

  @doc "Reads an AES header descriptor without exposing salt, IV or check bytes."
  @spec encryption(binary(), boolean()) :: map()
  def encryption(bytes, file?) do
    with {:ok, version, rest} <- vint(bytes),
         {:ok, flags, <<kdf, _salt::binary-size(16), rest::binary>>} <- vint(rest),
         {:ok, _, rest} <- take(rest, if(file?, do: 16, else: 0)),
         {:ok, _, _} <- take(rest, if(flag?(flags, 1), do: 12, else: 0)) do
      %{
        kind: :encryption,
        version: version,
        algorithm: if(version == 0, do: :aes256, else: :unknown),
        flags: flags,
        kdf_log2: kdf,
        password_check: flag?(flags, 1),
        keyed_checksums: file? and flag?(flags, 2)
      }
    else
      _ -> %{kind: :invalid}
    end
  end

  defp times(bytes) do
    with {:ok, flags, rest} <- vint(bytes),
         {:ok, time, rest} <- time(rest, flags, 2),
         {:ok, created, rest} <- time(rest, flags, 4),
         {:ok, access, rest} <- time(rest, flags, 8),
         {:ok, fractions} <- fractions(rest, flags, [2, 4, 8], []) do
      %{
        kind: :timestamps,
        flags: flags,
        modified_at: time,
        created_at: created,
        accessed_at: access,
        nanoseconds: fractions
      }
    else
      _ -> %{kind: :invalid}
    end
  end

  defp time(bytes, flags, mask) when band(flags, mask) == 0, do: {:ok, nil, bytes}

  defp time(<<value::little-32, rest::binary>>, flags, _) when band(flags, 1) != 0,
    do: {:ok, ZIPFields.unix_time(value), rest}

  defp time(<<value::little-64, rest::binary>>, flags, _) when band(flags, 1) == 0,
    do: {:ok, ZIPFields.filetime(value), rest}

  defp time(_, _, _), do: :error
  defp fractions(_, flags, _, _) when band(flags, 17) != 17, do: {:ok, []}
  defp fractions(_, _, [], result), do: {:ok, Enum.reverse(result)}

  defp fractions(bytes, flags, [mask | masks], result) when band(flags, mask) == 0,
    do: fractions(bytes, flags, masks, [nil | result])

  defp fractions(<<ns::little-32, rest::binary>>, flags, [_ | masks], result)
       when ns < 1_000_000_000, do: fractions(rest, flags, masks, [ns | result])

  defp fractions(_, _, _, _), do: :error

  defp redirect(bytes) do
    with {:ok, type, rest} <- vint(bytes),
         {:ok, flags, rest} <- vint(rest),
         {:ok, name, _} <- string(rest) do
      %{
        kind: :redirection,
        type:
          Map.get(
            %{
              1 => :unix_symlink,
              2 => :windows_symlink,
              3 => :junction,
              4 => :hardlink,
              5 => :file_copy
            },
            type,
            :unknown
          ),
        type_id: type,
        target: name,
        target_directory: flag?(flags, 1),
        path_issues: RARFields.path_issues(name)
      }
    else
      _ -> %{kind: :invalid}
    end
  end

  defp owner(bytes) do
    with {:ok, flags, rest} <- vint(bytes),
         {:ok, user, rest} <- owner_name(rest, flags, 1),
         {:ok, group, rest} <- owner_name(rest, flags, 2),
         {:ok, uid, rest} <- optional(rest, flags, 4),
         {:ok, gid, _} <- optional(rest, flags, 8) do
      %{kind: :owner, user: user, group: group, uid: uid, gid: gid}
    else
      _ -> %{kind: :invalid}
    end
  end

  defp owner_name(bytes, flags, mask) when band(flags, mask) != 0, do: string(bytes)
  defp owner_name(bytes, _, _), do: {:ok, nil, bytes}
end
