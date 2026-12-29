defmodule FormatParser.Archive.TarHeader do
  @moduledoc "Checksum-gated POSIX ustar, GNU and legacy V7 TAR header metadata."
  alias FormatParser.Archive.TarFields
  alias FormatParser.Archive.ZIPFields

  @doc "Recognizes a valid known magic or a conservative checksum-validated V7 header."
  @spec recognizable?(binary()) :: boolean()
  def recognizable?(file) do
    case ZIPFields.slice(file, 257, 8) do
      <<"ustar", 0, "00">> -> true
      <<"ustar ", 32, 0>> -> true
      _ -> legacy?(file)
    end
  end

  defp legacy?(file) do
    case ZIPFields.slice(file, 0, 512) do
      <<_::binary-size(257), 0::2040>> = bytes ->
        case parse(bytes, 0) do
          {:ok, %{format_variant: :v7, type: type, name: name, numeric_encodings: encodings}} ->
            type in [
              :regular,
              :directory,
              :hardlink,
              :symlink,
              :character_device,
              :block_device,
              :fifo,
              :contiguous
            ] and name != "" and encodings.mode != :blank and encodings.size != :blank

          _ ->
            false
        end

      _ ->
        false
    end
  end

  @doc "Reads one 512-byte checksum-validated header."
  @spec parse(binary(), non_neg_integer()) :: {:ok, map()} | {:error, atom()}
  def parse(bytes, offset) do
    with {:ok, checksum} <- TarFields.checksum(bytes),
         true <- checksum.valid,
         {:ok, variant} <- variant(bytes),
         {:ok, base} <- base_fields(bytes, variant),
         {:ok, info} <- extension(bytes, variant) do
      {:ok,
       Map.merge(Map.merge(base, info), %{
         header_offset: offset,
         format_variant: variant,
         header_checksum: checksum,
         header_checksum_valid: true
       })}
    else
      false -> {:error, :invalid_tar_header_checksum}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_or_truncated_tar_header}
    end
  end

  defp variant(<<_::binary-size(257), "ustar", 0, "00", _::binary>>), do: {:ok, :ustar}
  defp variant(<<_::binary-size(257), "ustar ", 32, 0, _::binary>>), do: {:ok, :gnu}
  defp variant(<<_::binary-size(257), 0::2040>>), do: {:ok, :v7}
  defp variant(_), do: {:error, :unsupported_tar_header_variant}

  defp base_fields(
         <<raw_name::binary-size(100), mode::binary-size(8), uid::binary-size(8),
           gid::binary-size(8), size::binary-size(12), mtime::binary-size(12),
           _checksum::binary-size(8), flag, raw_link::binary-size(100), _::binary>>,
         variant
       ) do
    with {:ok, fields, formats} <-
           numbers(mode: mode, uid: uid, gid: gid, size: size, mtime: mtime),
         true <- fields.size >= 0 and fields.mode >= 0 do
      {name, encoding} = TarFields.text(raw_name)
      {link, link_encoding} = TarFields.text(raw_link)
      type = type(flag, variant, name)

      if name != "" do
        {:ok,
         Map.merge(fields, %{
           name: name,
           name_encoding: encoding,
           link_name: if(link != "", do: link),
           link_encoding: if(link != "", do: link_encoding),
           type_flag: flag,
           type: type,
           modified_at: TarFields.unix_time(fields.mtime),
           numeric_encodings: formats
         })}
      else
        {:error, :empty_tar_entry_name}
      end
    else
      _ -> {:error, :invalid_tar_numeric_fields}
    end
  end

  defp base_fields(_, _), do: {:error, :truncated_tar_header}

  defp numbers(fields) do
    Enum.reduce_while(fields, {:ok, %{}, %{}}, fn {key, raw}, {:ok, acc, formats} ->
      case TarFields.number(raw) do
        {:ok, number, encoding} ->
          {:cont, {:ok, Map.put(acc, key, number), Map.put(formats, key, encoding)}}

        _ ->
          {:halt, :error}
      end
    end)
  end

  defp extension(_, :v7), do: {:ok, %{}}

  defp extension(
         <<_::binary-size(265), uname::binary-size(32), gname::binary-size(32),
           major::binary-size(8), minor::binary-size(8), rest::binary>>,
         variant
       ) do
    with {:ok, fields, encodings} <- numbers(device_major: major, device_minor: minor),
         {:ok, extra} <- extended_fields(rest, variant) do
      {user, _} = TarFields.text(uname)
      {group, _} = TarFields.text(gname)

      {:ok,
       Map.merge(Map.merge(fields, extra), %{
         uname: user,
         gname: group,
         device_numeric_encodings: encodings
       })}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_tar_device_fields}
    end
  end

  defp extension(_, _), do: {:error, :truncated_tar_extended_header}

  defp extended_fields(<<prefix::binary-size(155), _::binary>>, :ustar) do
    {prefix, encoding} = TarFields.text(prefix)
    {:ok, %{prefix: prefix, prefix_encoding: encoding}}
  end

  defp extended_fields(
         <<atime::binary-size(12), ctime::binary-size(12), offset::binary-size(12), _::binary>>,
         :gnu
       ) do
    case numbers(atime: atime, ctime: ctime, volume_offset: offset) do
      {:ok, info, formats} ->
        {:ok,
         %{
           accessed_at: if(formats.atime != :blank, do: TarFields.unix_time(info.atime)),
           changed_at: if(formats.ctime != :blank, do: TarFields.unix_time(info.ctime)),
           volume_offset: if(formats.volume_offset != :blank, do: info.volume_offset)
         }}

      _ ->
        {:error, :invalid_gnu_tar_fields}
    end
  end

  defp extended_fields(_, _), do: {:error, :invalid_tar_extended_header}

  defp type(flag, :v7, name) when flag in [0, ?0],
    do: if(String.ends_with?(name, "/"), do: :directory, else: :regular)

  defp type(flag, _, _) do
    Map.get(
      %{
        0 => :regular,
        ?0 => :regular,
        ?1 => :hardlink,
        ?2 => :symlink,
        ?3 => :character_device,
        ?4 => :block_device,
        ?5 => :directory,
        ?6 => :fifo,
        ?7 => :contiguous,
        ?x => :pax_local,
        ?g => :pax_global,
        ?L => :gnu_long_name,
        ?K => :gnu_long_link,
        ?S => :gnu_sparse,
        ?D => :gnu_dump_directory,
        ?M => :gnu_multivolume,
        ?V => :gnu_volume
      },
      flag,
      :unknown
    )
  end
end
