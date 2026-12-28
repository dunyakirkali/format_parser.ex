defmodule FormatParser.Document.EPUB do
  @moduledoc """
  EPUB 2/3 Open Container Format metadata. Reads exact mimetype and rootfiles,
  package/navigation descriptors and DRM indicators, never book contents,
  scripts, embedded media, decryption or external resources.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{EPUBPackage, EPUBPath, EPUBXML, OPCZIP}
  @mimetype "application/epub+zip"
  @ocf "urn:oasis:names:tc:opendocument:xmlns:container"
  @enc "http://www.w3.org/2001/04/xmlenc#"
  @rendition "http://www.idpf.org/2013/rendition"
  @ds "http://www.w3.org/2000/09/xmldsig#"

  @doc "Checks exact EPUB mimetype member using the shared bounded ZIP reader."
  @spec detect(map()) :: {boolean(), map()}
  def detect(zip) do
    case EPUBPath.entry(zip, "mimetype") do
      %{size: 20} ->
        {value, zip} = OPCZIP.read(zip, "mimetype")
        {value == @mimetype, zip}

      _ ->
        {false, zip}
    end
  end

  @doc "Reads OCF container, root packages, navigation and protection descriptors."
  @spec parse(map()) :: Document.t()
  def parse(zip) do
    conformant = mimetype_layout?(zip)

    zip =
      if conformant, do: zip, else: OPCZIP.warn(zip, {"mimetype", :nonconformant_epub_mimetype})

    {container, zip} =
      EPUBXML.read(
        zip,
        "META-INF/container.xml",
        %{version: nil, rootfiles: [], rootfile_count: 0},
        &container_event/2
      )

    roots =
      container.rootfiles
      |> Enum.reverse()
      |> Enum.map(&Map.merge(&1, EPUBPath.reference(zip, &1.full_path, nil)))

    {security, zip} = security(zip)
    zip = Map.put(zip, :encrypted_parts, security.encrypted_parts)
    {packages, zip} = Enum.map_reduce(roots, zip, &read_package/2)

    zip =
      if container.rootfile_count > length(roots),
        do: OPCZIP.warn(zip, :rootfile_limit),
        else: zip

    %Document{
      format: :epub,
      intrinsics: %{
        mimetype: @mimetype,
        mimetype_conformant: conformant,
        container_version: container.version,
        rootfile_count: container.rootfile_count,
        rootfiles: roots,
        packages: packages,
        primary_package: Enum.find(packages, &is_map/1),
        security: security,
        package: inventory(zip),
        complete: zip.warnings == [] and roots != [] and Enum.all?(packages, &is_map/1),
        warnings: Enum.reverse(zip.warnings)
      }
    }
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

  defp container_event({:start, [{"container", @ocf}], attrs}, acc),
    do: %{acc | version: attrs[{"version", nil}]}

  defp container_event(
         {:start, [{"rootfile", @ocf}, {"rootfiles", @ocf}, {"container", @ocf}], attrs},
         acc
       ) do
    root = %{
      full_path: attrs[{"full-path", nil}],
      media_type: attrs[{"media-type", nil}],
      rendition: Map.new(for {{name, @rendition}, value} <- attrs, do: {name, value})
    }

    %{acc | rootfiles: take(acc.rootfiles, root, 32), rootfile_count: acc.rootfile_count + 1}
  end

  defp container_event(_, acc), do: acc

  defp read_package(
         %{present: true, media_type: "application/oebps-package+xml", part: part} = root,
         zip
       )
       when is_binary(part),
       do: EPUBPackage.read(zip, root)

  defp read_package(root, zip),
    do: {nil, OPCZIP.warn(zip, {root.full_path, :unresolved_rootfile})}

  defp security(zip) do
    encryption = present?(zip, "META-INF/encryption.xml")
    signatures = present?(zip, "META-INF/signatures.xml")
    rights = present?(zip, "META-INF/rights.xml")
    license = present?(zip, "META-INF/license.lcpl")

    {enc, zip} =
      if encryption,
        do:
          EPUBXML.read(zip, "META-INF/encryption.xml", %{entries: [], current: nil}, &enc_event/2),
        else: {%{entries: []}, zip}

    {sig, zip} =
      if signatures,
        do: EPUBXML.read(zip, "META-INF/signatures.xml", %{count: 0}, &signature_event/2),
        else: {%{count: 0}, zip}

    entries =
      enc.entries
      |> Enum.reverse()
      |> Enum.map(&Map.merge(&1, EPUBPath.reference(zip, &1.href, nil)))

    paths = entries |> Enum.map(& &1.part) |> Enum.reject(&is_nil/1)

    {%{
       encryption_present: encryption,
       encrypted_resources: entries,
       encrypted_parts: paths,
       signatures_present: signatures,
       signature_count: sig.count,
       rights_present: rights,
       lcp_license_present: license,
       drm_indicator: encryption or rights or license
     }, zip}
  end

  defp enc_event({:start, [{"EncryptedData", @enc} | _], _}, acc),
    do: %{acc | current: %{algorithm: nil, href: nil}}

  defp enc_event({:start, [{"EncryptionMethod", @enc} | _], attrs}, %{current: current} = acc)
       when is_map(current),
       do: %{acc | current: %{current | algorithm: attrs[{"Algorithm", nil}]}}

  defp enc_event({:start, [{"CipherReference", @enc} | _], attrs}, %{current: current} = acc)
       when is_map(current),
       do: %{acc | current: %{current | href: attrs[{"URI", nil}]}}

  defp enc_event({:end, [{"EncryptedData", @enc} | _]}, %{current: current} = acc)
       when is_map(current),
       do: %{acc | current: nil, entries: take(acc.entries, current, 2048)}

  defp enc_event(_, acc), do: acc

  defp signature_event({:start, [{"Signature", @ds} | _], _}, acc),
    do: Map.update!(acc, :count, &(&1 + 1))

  defp signature_event(_, acc), do: acc

  defp present?(zip, path), do: not is_nil(EPUBPath.entry(zip, path))

  defp inventory(zip) do
    entries = Map.values(zip.entries)

    %{
      entry_count: length(entries),
      compressed_bytes: Enum.sum(Enum.map(entries, & &1.compressed_size)),
      uncompressed_bytes: Enum.sum(Enum.map(entries, & &1.size)),
      zip_encrypted_entry_count: Enum.count(entries, &(Bitwise.band(&1.flags, 1) != 0))
    }
  end

  defp take(list, v, n) when length(list) < n, do: [v | list]
  defp take(list, _, _), do: list
end
