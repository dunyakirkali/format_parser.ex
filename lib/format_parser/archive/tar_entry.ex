defmodule FormatParser.Archive.TarEntry do
  @moduledoc "Applies bounded inherited/local PAX and GNU long-name metadata to checksum-valid TAR headers."
  alias FormatParser.Archive.{TarFields, TarPax}

  @doc "Applies metadata overrides and the effective stored archive size."
  @spec apply(map(), map(), map() | nil, map() | nil) :: {:ok, map()} | {:error, atom()}
  def apply(header, values, long_name, long_link) do
    with {:ok, size} <- stored_size(values, header.size) do
      path =
        Map.get(values, "GNU.sparse.name") || Map.get(values, "path") || long_value(long_name) ||
          full_path(header)

      link = Map.get(values, "linkpath") || long_value(long_link) || header.link_name

      name_encoding =
        encoding(values, ["GNU.sparse.name", "path"], long_name, base_encoding(header))

      {overrides, warnings} = overrides(values)

      result =
        Map.merge(
          header,
          Map.merge(overrides, %{
            header_name: header.name,
            header_link_name: header.link_name,
            header_size_value: header.size,
            name: path,
            name_encoding: name_encoding,
            link_name: link,
            link_encoding: encoding(values, ["linkpath"], long_link, header.link_encoding),
            archive_data_size: size,
            path_issues: TarFields.path_issues(path),
            link_path_issues: if(link, do: TarFields.path_issues(link), else: []),
            permissions: Bitwise.band(header.mode, 0o7777),
            pax_keys: Enum.sort(Map.keys(values)),
            warnings: warnings
          })
        )

      {:ok, result}
    end
  end

  defp base_encoding(%{prefix_encoding: :latin1_fallback}), do: :latin1_fallback
  defp base_encoding(header), do: header.name_encoding

  defp long_value(nil), do: nil
  defp long_value(%{value: value}), do: value

  defp encoding(values, keys, long, fallback) do
    cond do
      Enum.any?(keys, &Map.get(values, &1)) -> :pax_utf8
      long -> long.encoding
      true -> fallback
    end
  end

  defp full_path(%{prefix: prefix, name: name}) when prefix != "", do: prefix <> "/" <> name
  defp full_path(header), do: header.name

  defp stored_size(%{"size" => value}, _) when is_binary(value) do
    case TarPax.uint(value) do
      {:ok, size} -> {:ok, size}
      _ -> {:error, :invalid_tar_pax_size}
    end
  end

  defp stored_size(%{"size" => _}, _), do: {:error, :invalid_tar_pax_size}
  defp stored_size(_, size), do: {:ok, size}

  defp overrides(values) do
    fields = [
      {"uid", :uid, &TarPax.uint/1},
      {"gid", :gid, &TarPax.uint/1},
      {"uname", :uname, &{:ok, &1}},
      {"gname", :gname, &{:ok, &1}},
      {"mtime", :modified_time, &TarPax.timestamp/1},
      {"atime", :accessed_time, &TarPax.timestamp/1},
      {"ctime", :changed_time, &TarPax.timestamp/1},
      {"LIBARCHIVE.creationtime", :created_time, &TarPax.timestamp/1},
      {"SCHILY.birthtime", :created_time, &TarPax.timestamp/1},
      {"SCHILY.devmajor", :device_major, &TarPax.uint/1},
      {"SCHILY.devminor", :device_minor, &TarPax.uint/1}
    ]

    Enum.reduce(fields, {%{}, []}, fn {key, field, decoder}, {acc, issues} ->
      case Map.fetch(values, key) do
        :error ->
          {acc, issues}

        {:ok, value} ->
          decode_override(value, field, decoder, acc, issues)
      end
    end)
  end

  defp decode_override(value, field, decoder, acc, issues) do
    case decoder.(value) do
      {:ok, parsed} -> {apply_override(acc, field, parsed), issues}
      _ -> {acc, [:invalid_tar_pax_value | issues]}
    end
  end

  defp apply_override(acc, :modified_time, value),
    do: Map.merge(acc, %{modified_time: value, modified_at: value.datetime})

  defp apply_override(acc, :accessed_time, value),
    do: Map.merge(acc, %{accessed_time: value, accessed_at: value.datetime})

  defp apply_override(acc, :changed_time, value),
    do: Map.merge(acc, %{changed_time: value, changed_at: value.datetime})

  defp apply_override(acc, :created_time, value),
    do: Map.merge(acc, %{created_time: value, created_at: value.datetime})

  defp apply_override(acc, field, value), do: Map.put(acc, field, value)
end
