defmodule FormatParser.Document.ODFPackage do
  @moduledoc """
  Shared OpenDocument package metadata. Inspects the exact MIME member,
  root manifest, declared resources, and protection descriptors. Reads only
  explicitly selected root XML parts; never follows links or nested objects.
  """
  alias FormatParser.Document.{EPUBPath, OPCXML, OPCZIP}
  @manifest "urn:oasis:names:tc:opendocument:xmlns:manifest:1.0"
  @signature "http://www.w3.org/2000/09/xmldsig#"
  @mime_prefix "application/vnd.oasis.opendocument."

  @doc "Reads an exact ODF MIME type from the package's first-class mimetype member."
  @spec detect(map()) :: {atom() | nil, binary() | nil, map()}
  def detect(zip) do
    case EPUBPath.entry(zip, "mimetype") do
      %{size: size} when size in 32..128 ->
        {mime, zip} = OPCZIP.read(zip, "mimetype")
        {format(mime), mime, zip}

      _ ->
        {nil, nil, zip}
    end
  end

  defp format(@mime_prefix <> type)
       when type in ["text", "text-template", "text-master", "text-master-template", "text-web"],
       do: :odt

  defp format(@mime_prefix <> type) when type in ["spreadsheet", "spreadsheet-template"], do: :ods

  defp format(@mime_prefix <> type) when type in ["presentation", "presentation-template"],
    do: :odp

  defp format(@mime_prefix <> type)
       when type in [
              "graphics",
              "graphics-template",
              "chart",
              "chart-template",
              "formula",
              "formula-template",
              "image",
              "image-template",
              "database"
            ],
       do: :odf

  defp format(_), do: nil

  @doc "Reads bounded manifest and signature descriptors and marks encrypted members."
  @spec read(map(), binary()) :: {map(), map()}
  def read(zip, mime) do
    names = zip.entries |> Map.values() |> Enum.map(& &1.name) |> Enum.sort() |> List.to_tuple()
    zip = Map.put(zip, :odf_names, names)
    conformant = mimetype_layout?(zip)

    zip =
      if conformant, do: zip, else: OPCZIP.warn(zip, {"mimetype", :nonconformant_odf_mimetype})

    init = %{root: false, version: nil, entries: [], entry_count: 0, current: nil}
    {manifest, zip} = xml(zip, "META-INF/manifest.xml", init, &manifest_event/2, true)
    entries = manifest.entries |> Enum.reverse() |> Enum.map(&manifest_entry(&1, zip))
    root = Enum.find(entries, &(&1.path == "/"))
    zip = validate(zip, manifest, root, mime)
    encrypted = Enum.filter(entries, & &1.encryption)
    paths = Enum.map(encrypted, & &1.path)
    zip = Map.put(zip, :encrypted_parts, paths)
    {signatures, zip} = signatures(zip)
    inventory = inventory(zip, entries)

    {%{
       mimetype: mime,
       mimetype_conformant: conformant,
       version: manifest.version,
       root: root,
       manifest_entry_count: manifest.entry_count,
       manifest: entries,
       inventory: inventory,
       security: %{
         encrypted: encrypted != [] or inventory.zip_encrypted_entry_count > 0,
         encrypted_resources: encrypted,
         signatures: signatures,
         signatures_present: signatures != [],
         macro_parts: inventory.macro_parts,
         macros_present: inventory.macro_parts != []
       }
     }, zip}
  end

  defp mimetype_layout?(zip) do
    case {EPUBPath.entry(zip, "mimetype"), zip.file} do
      {%{offset: 0, method: 0, flags: flags},
       <<80, 75, 3, 4, _::binary-size(22), 8::little-16, 0::little-16, "mimetype", _::binary>>} ->
        Bitwise.band(flags, 8) == 0

      _ ->
        false
    end
  end

  defp validate(zip, manifest, root, mime) do
    zip = if manifest.root, do: zip, else: OPCZIP.warn(zip, :invalid_odf_manifest)

    zip =
      if manifest.entry_count > length(manifest.entries),
        do: OPCZIP.warn(zip, :manifest_entry_limit),
        else: zip

    if root && root.media_type == mime,
      do: zip,
      else: OPCZIP.warn(zip, :manifest_mimetype_mismatch)
  end

  defp manifest_event({:start, [{"manifest", @manifest}], attrs}, acc),
    do: %{acc | root: true, version: attrs[{"version", @manifest}]}

  defp manifest_event({:start, [{"file-entry", @manifest}, {"manifest", @manifest}], attrs}, acc) do
    value = %{
      path: attrs[{"full-path", @manifest}],
      media_type: attrs[{"media-type", @manifest}],
      version: attrs[{"version", @manifest}],
      declared_size: integer(attrs[{"size", @manifest}]),
      encryption: nil
    }

    %{acc | current: value, entry_count: acc.entry_count + 1}
  end

  defp manifest_event(
         {:start, [{"encryption-data", @manifest}, {"file-entry", @manifest} | _], attrs},
         %{current: current} = acc
       )
       when is_map(current) do
    encryption = %{"checksum-type" => attrs[{"checksum-type", @manifest}]}
    %{acc | current: %{current | encryption: encryption}}
  end

  defp manifest_event(
         {:start, [{name, @manifest}, {"encryption-data", @manifest} | _], attrs},
         %{current: %{encryption: enc} = current} = acc
       )
       when is_map(enc) and name in ["algorithm", "key-derivation", "start-key-generation"] do
    fields =
      attributes(attrs, @manifest)
      |> Map.take(
        ~w(algorithm-name key-derivation-name iteration-count key-size start-key-generation-name)
      )

    %{acc | current: %{current | encryption: Map.put(enc, name, fields)}}
  end

  defp manifest_event({:end, [{"file-entry", @manifest} | _]}, %{current: current} = acc)
       when is_map(current),
       do: %{
         acc
         | current: nil,
           entries: if(acc.entry_count <= 8192, do: [current | acc.entries], else: acc.entries)
       }

  defp manifest_event(_, acc), do: acc

  defp manifest_entry(%{path: "/"} = entry, _),
    do: Map.merge(entry, %{present: true, size: nil, compressed_size: nil})

  defp manifest_entry(entry, zip) do
    path = entry.path
    member = if is_binary(path), do: EPUBPath.entry(zip, path)
    exists = not is_nil(member) or directory_present?(zip, path)

    Map.merge(entry, %{
      present: exists,
      size: if(member, do: member.size),
      compressed_size: if(member, do: member.compressed_size)
    })
  end

  defp directory_present?(zip, path) when is_binary(path) do
    String.ends_with?(path, "/") and match?({:ok, _}, OPCZIP.key(path)) and
      prefix_present?(zip.odf_names, path)
  end

  defp directory_present?(_, _), do: false

  defp prefix_present?(names, path) do
    index = lower_bound(names, path, 0, tuple_size(names))
    index < tuple_size(names) and String.starts_with?(elem(names, index), path)
  end

  defp lower_bound(_, _, low, high) when low >= high, do: low

  defp lower_bound(names, path, low, high) do
    mid = div(low + high, 2)

    if elem(names, mid) < path,
      do: lower_bound(names, path, mid + 1, high),
      else: lower_bound(names, path, low, mid)
  end

  @doc "Describes an internal or external root-document resource reference without opening it."
  @spec reference(map(), term()) :: map()
  def reference(zip, href) do
    value = EPUBPath.reference(zip, href, "content.xml")

    directory =
      is_binary(value.part) and not value.present and directory_present?(zip, value.part <> "/")

    Map.merge(value, %{directory: directory, present: value.present or directory})
  end

  defp signatures(zip) do
    files =
      Enum.filter(
        [
          "META-INF/documentsignatures.xml",
          "META-INF/macrosignatures.xml",
          "META-INF/packagesignatures.xml"
        ],
        &present?(zip, &1)
      )

    Enum.map_reduce(files, zip, fn path, state ->
      {count, state} = xml(state, path, 0, &signature_event/2, false)
      {%{path: path, signature_count: count}, state}
    end)
  end

  defp signature_event({:start, [{"Signature", @signature} | _], _}, acc), do: acc + 1
  defp signature_event(_, acc), do: acc

  defp inventory(zip, manifest) do
    files = Map.values(zip.entries)
    media = Enum.filter(manifest, &media?(&1.media_type))
    embedded = Enum.filter(manifest, &embedded?/1)

    macros =
      files
      |> Enum.filter(&macro?(&1.name))
      |> Enum.take(512)
      |> Enum.map(&Map.take(&1, [:name, :size, :compressed_size]))

    %{
      entry_count: length(files),
      compressed_bytes: Enum.sum(Enum.map(files, & &1.compressed_size)),
      uncompressed_bytes: Enum.sum(Enum.map(files, & &1.size)),
      media_type_counts: Enum.frequencies_by(manifest, &(&1.media_type || "unknown")),
      media_parts: Enum.take(media, 512),
      embedded_parts: Enum.take(embedded, 512),
      macro_parts: macros,
      thumbnail_present: present?(zip, "Thumbnails/thumbnail.png"),
      zip_encrypted_entry_count: Enum.count(files, &(Bitwise.band(&1.flags, 1) != 0))
    }
  end

  defp media?(type) when is_binary(type),
    do: String.starts_with?(type, ["image/", "audio/", "video/"])

  defp media?(_), do: false

  defp embedded?(%{path: path, media_type: type}) when is_binary(path) and is_binary(type),
    do:
      path != "/" and
        (String.starts_with?(type, @mime_prefix) or
           String.contains?(path, ["ObjectReplacements/", "Object "]))

  defp embedded?(_), do: false
  defp macro?(name), do: String.starts_with?(name, ["Basic/", "Scripts/"])

  @doc "Reads selected root XML under shared ZIP limits, excluding declared encrypted parts."
  @spec xml(map(), binary(), term(), (term(), term() -> term()), boolean()) :: {term(), map()}
  def xml(zip, path, initial, reducer, required \\ false) do
    cond do
      path in Map.get(zip, :encrypted_parts, []) ->
        {initial, OPCZIP.warn(zip, {path, :encrypted_odf_part})}

      present?(zip, path) ->
        read_xml(zip, path, initial, reducer)

      required ->
        {initial, OPCZIP.warn(zip, {path, :missing_odf_part})}

      true ->
        {initial, zip}
    end
  end

  defp read_xml(zip, path, initial, reducer) do
    {data, zip} = OPCZIP.read(zip, path)

    if is_binary(data) do
      {value, complete} = OPCXML.reduce(data, initial, reducer)
      {value, if(complete, do: zip, else: OPCZIP.warn(zip, {path, :incomplete_xml}))}
    else
      {initial, zip}
    end
  end

  @doc "Checks exact case-sensitive member presence."
  @spec present?(map(), binary()) :: boolean()
  def present?(zip, path), do: not is_nil(EPUBPath.entry(zip, path))

  @doc "Retains attributes from a particular ODF namespace."
  @spec attributes(map(), binary()) :: map()
  def attributes(attrs, ns),
    do: Map.new(for {{name, uri}, value} <- attrs, uri == ns, do: {name, value})

  @doc "Parses a bounded lexical integer."
  @spec integer(term()) :: integer() | nil
  def integer(value) when is_binary(value) and byte_size(value) <= 32 do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  def integer(_), do: nil

  @doc "Prepend a descriptor within its collection limit."
  @spec take(list(), term(), non_neg_integer()) :: list()
  def take(list, val, limit) when length(list) < limit, do: [val | list]
  def take(list, _, _), do: list
end
