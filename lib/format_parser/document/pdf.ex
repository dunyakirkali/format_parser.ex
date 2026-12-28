defmodule FormatParser.Document.PDF do
  @moduledoc """
  PDF document metadata reader based on ISO 32000. Resolves declared xrefs
  and structural objects only; never renders pages, extracts page text,
  executes actions, decrypts documents or reads embedded file payloads.
  """
  import Bitwise
  alias FormatParser.Document

  alias FormatParser.Document.{
    PDFExtras,
    PDFObjects,
    PDFPages,
    PDFSyntax,
    PDFText,
    PDFXMP,
    PDFXRef
  }

  @doc "Parses PDF metadata, preserving the existing page_count intrinsic."
  @spec parse(binary()) :: Document.t() | {:error, binary()}
  def parse(<<"%PDF", _::binary>> = file) do
    header = header_version(file)
    linearized = linearization(file)
    xref = PDFXRef.read(file)
    encrypted = not is_nil(xref.trailer["Encrypt"])
    state = PDFObjects.new(file, xref.entries, encrypted)
    {catalog, state} = PDFObjects.resolve(xref.trailer["Root"], state)
    catalog = if is_map(catalog), do: catalog, else: %{}
    {pages, state} = PDFPages.read(catalog["Pages"], state)
    {info, state} = info(xref.trailer["Info"], state)
    {xmp, state} = xmp(catalog["Metadata"], state)
    {forms, state} = PDFExtras.forms(catalog["AcroForm"], state)
    {attachments, state} = PDFExtras.attachments(catalog, pages.attachment_refs, state)
    {encryption, state} = encryption(xref.trailer["Encrypt"], state)
    {catalog_metadata, state} = catalog_metadata(catalog, state)
    {page_count, source} = page_count(pages, linearized)

    %Document{
      format: :pdf,
      intrinsics: %{
        page_count: page_count,
        page_count_source: source,
        header_version: header,
        version: effective_version(header, catalog_metadata[:version]),
        linearized: linearized,
        info: info,
        xmp: xmp,
        catalog: catalog_metadata,
        pages: pages.pages,
        page_tree: Map.drop(pages, [:pages, :attachment_refs, :attachment_refs_complete]),
        forms: forms,
        attachments:
          Map.update!(attachments, :complete, &(&1 and pages.attachment_refs_complete)),
        encrypted: encrypted,
        encryption: encryption,
        document_ids: ids(xref.trailer["ID"]),
        cross_reference: %{
          startxref: xref.startxref,
          revisions: xref.revisions,
          entry_count: map_size(xref.entries),
          complete: xref.complete,
          declared_size: xref.trailer["Size"]
        },
        complete: xref.complete and pages.complete and state.warning_count == 0,
        warnings: Enum.reverse(state.warnings),
        warning_count: state.warning_count
      }
    }
  end

  def parse(file), do: {:error, file}

  defp header_version(file) do
    case Regex.run(~r/\A%PDF-([0-9]\.[0-9])/, binary_part(file, 0, min(16, byte_size(file)))) do
      [_, version] -> version
      _ -> nil
    end
  end

  defp linearization(file) do
    data = binary_part(file, 0, min(65_536, byte_size(file)))
    offset = byte_size(data) - byte_size(PDFSyntax.skip(data))

    case PDFSyntax.indirect(file, offset) do
      {:ok, %{value: %{"Linearized" => version} = dict}}
      when is_number(version) and version > 0 ->
        %{
          version: version,
          declared_file_length: dict["L"],
          first_page_object: dict["O"],
          first_page_end: dict["E"],
          page_count: dict["N"],
          main_xref_offset: dict["T"],
          first_page_number: dict["P"],
          hint_offsets: dict["H"]
        }

      _ ->
        nil
    end
  end

  defp page_count(%{traversal_complete: true, observed_count: n}, _) when n > 0,
    do: {n, :page_tree}

  defp page_count(%{declared_count: n}, _) when is_integer(n) and n >= 0,
    do: {n, :declared_page_tree}

  defp page_count(_, %{page_count: n}) when is_integer(n) and n >= 0, do: {n, :linearized_header}
  defp page_count(_, _), do: {0, :unknown}

  defp info(_, %{encrypted: true} = state), do: {nil, state}

  defp info(ref, state) do
    case PDFObjects.resolve(ref, state) do
      {dict, state} when is_map(dict) ->
        standard = %{
          title: PDFText.text(dict["Title"]),
          author: PDFText.text(dict["Author"]),
          subject: PDFText.text(dict["Subject"]),
          keywords: PDFText.text(dict["Keywords"]),
          creator: PDFText.text(dict["Creator"]),
          producer: PDFText.text(dict["Producer"]),
          creation_date: PDFText.date(dict["CreationDate"]),
          modification_date: PDFText.date(dict["ModDate"]),
          trapped: PDFText.name(dict["Trapped"])
        }

        custom =
          dict
          |> Map.drop(
            ~w(Title Author Subject Keywords Creator Producer CreationDate ModDate Trapped)
          )
          |> Enum.map(fn {key, value} -> {key, PDFText.text(value)} end)
          |> Enum.reject(fn {_, v} -> is_nil(v) end)
          |> Map.new()

        {Map.put(standard, :custom, custom), state}

      {_, state} ->
        {nil, state}
    end
  end

  defp xmp(_, %{encrypted: true} = state), do: {nil, state}
  defp xmp(nil, state), do: {nil, state}

  defp xmp(ref, state) do
    case PDFObjects.object(ref, state) do
      {%{value: %{"Type" => {:name, "Metadata"}, "Subtype" => {:name, "XML"}}} = object, state} ->
        {data, state} = PDFObjects.stream(object, state)
        {if(is_binary(data), do: PDFXMP.parse(data)), state}

      {_, state} ->
        {nil, state}
    end
  end

  defp catalog_metadata(dict, state) do
    {mark, state} = PDFObjects.resolve(dict["MarkInfo"], state)
    {viewer, state} = PDFObjects.resolve(dict["ViewerPreferences"], state)
    {outlines, state} = PDFObjects.resolve(dict["Outlines"], state)
    {perms, state} = PDFObjects.resolve(dict["Perms"], state)
    perms = if is_map(perms), do: perms, else: %{}

    {signatures, state} =
      ~w(DocMDP UR UR3)
      |> Enum.map_reduce(state, fn label, s ->
        {sig, s} = PDFExtras.signature(perms[label], s)
        {if(sig, do: Map.put(sig, :role, label)), s}
      end)

    {%{
       version: PDFText.name(dict["Version"]),
       language: if(not state.encrypted, do: PDFText.text(dict["Lang"])),
       page_layout: PDFText.name(dict["PageLayout"]),
       page_mode: PDFText.name(dict["PageMode"]),
       marked: if(is_map(mark), do: mark["Marked"]),
       has_structure_tree: Map.has_key?(dict, "StructTreeRoot"),
       has_page_labels: Map.has_key?(dict, "PageLabels"),
       has_metadata: Map.has_key?(dict, "Metadata"),
       has_open_action: Map.has_key?(dict, "OpenAction"),
       has_additional_actions: Map.has_key?(dict, "AA"),
       has_names: Map.has_key?(dict, "Names"),
       outline_count: if(is_map(outlines), do: outlines["Count"]),
       viewer_preferences: viewer_preferences(viewer),
       permission_signatures: Enum.reject(signatures, &is_nil/1)
     }, state}
  end

  defp viewer_preferences(dict) when is_map(dict) do
    dict
    |> Map.take(
      ~w(HideToolbar HideMenubar HideWindowUI FitWindow CenterWindow DisplayDocTitle NonFullScreenPageMode Direction
      ViewArea ViewClip PrintArea PrintClip PrintScaling Duplex PickTrayByPDFSize PrintPageRange NumCopies)
    )
    |> Enum.map(fn {k, v} -> {k, simple(v)} end)
    |> Map.new()
  end

  defp viewer_preferences(_), do: nil
  defp simple({:name, v}), do: v
  defp simple(v) when is_boolean(v) or is_number(v), do: v
  defp simple(v) when is_list(v), do: Enum.filter(v, &is_number/1)
  defp simple(_), do: nil

  defp effective_version(header, catalog) when is_binary(header) and is_binary(catalog),
    do: if(Regex.match?(~r/^[0-9]\.[0-9]$/, catalog), do: max(header, catalog), else: header)

  defp effective_version(header, catalog), do: header || catalog

  defp encryption(nil, state), do: {nil, state}

  defp encryption(ref, state) do
    case PDFObjects.resolve(ref, state) do
      {dict, state} when is_map(dict) ->
        {filters, state} = PDFObjects.resolve(dict["CF"], state)

        filters = crypt_filters(filters)

        {%{
           filter: PDFText.name(dict["Filter"]),
           subfilter: PDFText.name(dict["SubFilter"]),
           version: dict["V"],
           revision: dict["R"],
           key_length_bits: dict["Length"],
           permissions_raw: dict["P"],
           permissions: permissions(dict["P"], dict["R"]),
           encrypt_metadata: Map.get(dict, "EncryptMetadata", true),
           stream_filter: PDFText.name(dict["StmF"]),
           string_filter: PDFText.name(dict["StrF"]),
           embedded_file_filter: PDFText.name(dict["EFF"]),
           crypt_filters: filters
         }, state}

      {_, state} ->
        {%{present: true, complete: false}, state}
    end
  end

  defp crypt_filters(filters) when is_map(filters),
    do: filters |> Enum.take(32) |> Map.new(&crypt_filter/1)

  defp crypt_filters(_), do: %{}

  defp crypt_filter({key, value}) when is_map(value),
    do:
      {key,
       %{
         method: PDFText.name(value["CFM"]),
         length: value["Length"],
         auth_event: PDFText.name(value["AuthEvent"])
       }}

  defp crypt_filter({key, _}), do: {key, nil}

  defp permissions(value, revision) when is_integer(value) do
    base = %{
      print: bit?(value, 3),
      modify: bit?(value, 4),
      copy: bit?(value, 5),
      annotate: bit?(value, 6)
    }

    if is_integer(revision) and revision >= 3,
      do:
        Map.merge(base, %{
          fill_forms: bit?(value, 9),
          accessibility: bit?(value, 10),
          assemble: bit?(value, 11),
          high_quality_print: bit?(value, 12)
        }),
      else: base
  end

  defp permissions(_, _), do: nil
  defp bit?(value, position), do: (value &&& 1 <<< (position - 1)) != 0

  defp ids(values) when is_list(values),
    do:
      Enum.flat_map(Enum.take(values, 2), fn
        {:string, data} when byte_size(data) <= 64 -> [Base.encode16(data, case: :lower)]
        _ -> []
      end)

  defp ids(_), do: []
end
