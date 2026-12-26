defmodule FormatParser.Document.MOBI do
  @moduledoc """
  Reads Mobipocket and Kindle KF8 ebook metadata without decompressing or
  decrypting the book. Recognizes the Palm database BOOK/MOBI identifier and
  bounds all reads by the record directory and enclosing record.
  """

  alias FormatParser.Document
  alias FormatParser.Document.MOBIMetadata

  @max_records 10_000

  @doc "Extracts metadata from a BOOK/MOBI Palm database."
  @spec parse(binary()) :: Document.t() | {:error, binary()}
  def parse(<<_::binary-size(60), "BOOKMOBI", _::binary>> = file) do
    {metadata, warnings} = database(file)
    %Document{format: :mobi, intrinsics: Map.put(metadata, :warnings, warnings)}
  end

  def parse(file), do: {:error, file}

  defp database(
         <<name::binary-size(32), attributes::16, version::16, created::32, modified::32,
           backup::32, modification_number::32, app_info::32, sort_info::32, "BOOKMOBI",
           unique_id_seed::32, next_list::32, count::16, entries::binary>> = file
       ) do
    pdb = %{
      name: name |> :binary.split(<<0>>) |> hd() |> :binary.copy(),
      attributes: attributes,
      version: version,
      creation_time_raw: created,
      modification_time_raw: modified,
      backup_time_raw: backup,
      modification_number: modification_number,
      app_info_offset: app_info,
      sort_info_offset: sort_info,
      type: "BOOK",
      creator: "MOBI",
      unique_id_seed: unique_id_seed,
      next_record_list: next_list,
      record_count: count
    }

    base = %{palm_database: pdb}

    if Bitwise.band(attributes, 1) != 0 do
      {base, [:resource_database_flag]}
    else
      directory(entries, count, file, base)
    end
  end

  defp database(_), do: {%{}, [:truncated_palm_database_header]}

  defp directory(_, count, _, base) when count > @max_records,
    do: {base, [:record_limit]}

  defp directory(_, 0, _, base), do: {base, [:missing_record_zero]}

  defp directory(entries, count, file, base) do
    size = count * 8

    case entries do
      <<table::binary-size(size), _::binary>> ->
        records = for <<offset::32, attr, uid::24 <- table>>, do: {offset, attr, uid}
        index_records(records, 78 + size, file, base)

      _ ->
        {base, [:truncated_record_directory]}
    end
  end

  defp index_records(records, minimum, file, base) do
    offsets = Enum.map(records, &elem(&1, 0))

    if hd(offsets) >= minimum and List.last(offsets) <= byte_size(file) and
         offsets == Enum.sort(offsets) do
      ends = tl(offsets) ++ [byte_size(file)]

      directory =
        records
        |> Enum.zip(ends)
        |> Enum.with_index()
        |> Enum.map(fn {{{offset, attr, uid}, next}, index} ->
          %{index: index, offset: offset, length: next - offset, attributes: attr, unique_id: uid}
        end)

      read_ebook(file, directory, base)
    else
      {base, [:invalid_record_offsets]}
    end
  end

  defp read_ebook(file, directory, base) do
    records = List.to_tuple(directory)
    {primary, warnings} = read_record(file, records, 0)
    {secondary, hybrid_warnings} = hybrid(file, records, primary)

    edition =
      cond do
        not is_nil(secondary) -> :hybrid
        get_in(primary, [:mobi_header, :version]) == 8 -> :kf8
        Map.has_key?(primary, :mobi_header) -> :mobipocket
        true -> :unknown
      end

    # These are references, not extracted or decrypted images.
    resources = resource_refs(file, records, primary)

    result =
      base
      |> Map.merge(primary)
      |> Map.merge(%{records: directory, edition: edition, image_references: resources})
      |> Map.put(:kf8, secondary)

    {result, warnings ++ hybrid_warnings ++ database_warnings(base.palm_database)}
  end

  defp database_warnings(%{next_record_list: next}) do
    if next != 0, do: [:nonzero_next_record_list], else: []
  end

  defp read_record(file, records, index) do
    case record_data(file, records, index) do
      {:ok, data} -> MOBIMetadata.parse(data)
      :error -> {%{}, [:record_out_of_bounds]}
    end
  end

  defp hybrid(file, records, primary) do
    case get_in(primary, [:metadata, :kf8_header_record]) do
      [index | _] when is_integer(index) and index > 0 and index < 0xFFFFFFFF ->
        read_hybrid(file, records, index)

      _ ->
        {nil, []}
    end
  end

  defp read_hybrid(file, records, index) do
    with {:ok, <<"BOUNDARY", _::binary>>} <- record_data(file, records, index - 1),
         {:ok, data} <- record_data(file, records, index) do
      {metadata, warnings} = MOBIMetadata.parse(data)

      if get_in(metadata, [:mobi_header, :version]) == 8 do
        {Map.put(metadata, :record_index, index), warnings}
      else
        {nil, [:invalid_kf8_header | warnings]}
      end
    else
      _ -> {nil, [:invalid_kf8_boundary]}
    end
  end

  defp resource_refs(file, records, primary) do
    first = get_in(primary, [:mobi_header, :first_image_record])

    for {role, key} <- [cover: :cover_offset, thumbnail: :thumbnail_offset],
        offset <- get_in(primary, [:metadata, key]) || [],
        is_integer(first) and first < 0xFFFFFFFF,
        is_integer(offset) and offset < 0xFFFFFFFF,
        into: %{} do
      index = first + offset

      ref =
        case record_data(file, records, index) do
          {:ok, data} -> records |> elem(index) |> Map.put(:signature, image_signature(data))
          :error -> %{index: index, invalid: true}
        end

      {role, ref}
    end
  end

  defp record_data(file, records, index) when index >= 0 and index < tuple_size(records) do
    %{offset: offset, length: length} = elem(records, index)
    {:ok, binary_part(file, offset, length)}
  end

  defp record_data(_, _, _), do: :error

  defp image_signature(<<0xFF, 0xD8, 0xFF, _::binary>>), do: :jpg
  defp image_signature(<<0x89, "PNG", 13, 10, 26, 10, _::binary>>), do: :png
  defp image_signature(<<"GIF87a", _::binary>>), do: :gif
  defp image_signature(<<"GIF89a", _::binary>>), do: :gif
  defp image_signature(<<"BM", _::binary>>), do: :bmp
  defp image_signature(<<"CRES", _::binary>>), do: :cres
  defp image_signature(_), do: :unknown
end
