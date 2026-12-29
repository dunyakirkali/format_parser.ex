defmodule FormatParser.EPUBMetadataTest do
  use ExUnit.Case, async: true
  @opf "http://www.idpf.org/2007/opf"
  @ocf "urn:oasis:names:tc:opendocument:xmlns:container"

  defp fixture(version), do: File.read!("priv/test-generated-epub#{version}.epub")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp members do
    {:ok, files} = :zip.extract(fixture(3), [:memory])
    files
  end

  defp pack(files) do
    {:ok, {_, binary}} =
      :zip.create(~c"test.epub", files, [:memory, {:uncompress, [~c"mimetype"]}])

    binary
  end

  defp replace(files, name, fun) do
    Enum.map(files, fn
      {^name, data} -> {name, fun.(data)}
      pair -> pair
    end)
  end

  test "EPUB 3.3 checked specimen: OCF, DC metadata, refinements, cover, spine and navigation" do
    parsed = FormatParser.parse(fixture(3))
    assert parsed.format == :epub
    assert parsed.nature == :document
    m = parsed.intrinsics
    assert m.complete and m.mimetype_conformant
    assert m.container_version == "1.0"
    assert [%{part: "OPS/book.opf", present: true}] = m.rootfiles
    [p] = m.packages
    assert p.complete
    assert p.version == "3.0"
    assert [%{value: "Synthetic EPUB 3"}] = p.metadata.dc["title"]

    assert [%{value: "Example Author", roles: ["aut"], refinements: refinements}] =
             p.metadata.dc["creator"]

    assert Enum.any?(refinements, &(&1.property == "file-as" and &1.value == "Author, Example"))
    assert p.metadata.unique_identifier == "urn:uuid:11111111-2222-4333-8444-555555555553"

    assert [%{property: "dcterms:modified", parsed_date: %{utc: ~U[2026-01-02 03:04:05Z]}}] =
             Enum.filter(p.metadata.meta, &(&1.property == "dcterms:modified"))

    assert [%{property: "rendition:layout", value: "reflowable"}] =
             p.metadata.rendition_properties

    assert p.manifest_count == 3 and p.spine_count == 1
    assert p.cover_image.part == "OPS/Images/cover.png"
    assert p.resources.media_types == %{"application/xhtml+xml" => 2, "image/png" => 1}
    assert [%{idref: "c", part: "OPS/Text/chapter.xhtml", linear: true, present: true}] = p.spine
    assert p.spine_attributes.page_progression_direction == "ltr"

    assert [
             %{types: ["toc"], link_count: 1, item_count: 1},
             %{types: ["landmarks"]},
             %{types: ["page-list"], links: [%{fragment: "p1"}]}
           ] = p.navigation.nav.groups

    output = inspect(m, limit: :infinity, printable_limit: :infinity)
    refute output =~ "BOOK SECRET"
    refute output =~ "NAV SECRET"
  end

  test "EPUB 2.0.1 checked specimen: legacy OPF creator/date roles, cover, guide and NCX" do
    m = metadata(fixture(2))
    assert m.complete and m.mimetype_conformant
    p = m.primary_package
    assert p.version == "2.0"
    assert [%{value: "Synthetic EPUB 2"}] = p.metadata.dc["title"]

    assert [%{value: "Example Author", role: "aut", roles: ["aut"], file_as: "Author, Example"}] =
             p.metadata.dc["creator"]

    assert [%{event: "publication", parsed_date: %{date: ~D[2026-01-02]}}] = p.metadata.dc["date"]
    assert p.cover_image.id == "cover"
    assert [%{type: "text", part: "OPS/Text/chapter.xhtml"}] = p.guide
    assert p.navigation.nav == nil
    assert p.navigation.ncx.counts == %{"navPoint" => 1, "pageTarget" => 1}
    assert p.navigation.ncx.head["dtb:totalPageCount"] == "1"

    assert [
             %{kind: "navPoint", part: "OPS/Text/chapter.xhtml"},
             %{kind: "pageTarget", fragment: "p1"}
           ] = p.navigation.ncx.entries

    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "NCX SECRET"
  end

  test "multiple rootfiles, percent escaped names, case sensitivity, internal and external references" do
    files =
      members()
      |> replace(
        ~c"META-INF/container.xml",
        &String.replace(
          &1,
          "</rootfiles>",
          "<rootfile full-path=\"OPS/second.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles>"
        )
      )
      |> replace(
        ~c"OPS/book.opf",
        &String.replace(&1, "Text/chapter.xhtml", "Text/chapter%20space.xhtml")
      )
      |> replace(
        ~c"OPS/nav.xhtml",
        &String.replace(&1, "Text/chapter.xhtml", "Text/chapter%20space.xhtml")
      )
      |> Enum.map(fn
        {~c"OPS/Text/chapter.xhtml", data} -> {~c"OPS/Text/chapter space.xhtml", data}
        entry -> entry
      end)

    original =
      Enum.find_value(files, fn {name, data} -> if name == ~c"OPS/book.opf", do: data end)

    m = metadata(pack(files ++ [{~c"OPS/second.opf", original}]))
    assert m.rootfile_count == 2
    assert Enum.map(m.packages, & &1.rootfile.part) == ["OPS/book.opf", "OPS/second.opf"]
    assert hd(m.primary_package.spine).part == "OPS/Text/chapter space.xhtml"

    file =
      members()
      |> replace(~c"OPS/book.opf", fn data ->
        String.replace(
          data,
          "</manifest>",
          "<item id=\"bad\" href=\"../../outside.xhtml\" media-type=\"application/xhtml+xml\"/><item id=\"case\" href=\"Text/Chapter.xhtml\" media-type=\"application/xhtml+xml\"/><item id=\"remote\" href=\"https://example.invalid/sound.ogg\" media-type=\"audio/ogg\"/><item id=\"payload\" href=\"data:text/plain,SECRET PAYLOAD\" media-type=\"text/plain\"/><item id=\"encoded\" href=\"Text/%2e%2e%2fother.xhtml\" media-type=\"application/xhtml+xml\"/></manifest>"
        )
      end)
      |> pack()

    m = metadata(file)
    refute m.complete
    p = m.primary_package
    assert p.resources.external_count == 2
    assert p.resources.missing_count == 3
    assert %{part: nil, present: false} = Enum.find(p.manifest, &(&1.id == "bad"))

    assert %{part: "OPS/Text/Chapter.xhtml", present: false} =
             Enum.find(p.manifest, &(&1.id == "case"))

    assert %{part: nil, present: false, external: true} =
             Enum.find(p.manifest, &(&1.id == "remote"))

    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET PAYLOAD"
  end

  test "encryption and signature descriptors never decode protected content or credentials" do
    encrypted =
      "<encryption xmlns=\"#{@ocf}\" xmlns:enc=\"http://www.w3.org/2001/04/xmlenc#\"><enc:EncryptedData><enc:EncryptionMethod Algorithm=\"http://www.w3.org/2001/04/xmlenc#aes128-cbc\"/><enc:CipherData><enc:CipherReference URI=\"OPS/nav.xhtml\"/></enc:CipherData></enc:EncryptedData></encryption>"

    signed =
      "<signatures xmlns=\"#{@ocf}\" xmlns:ds=\"http://www.w3.org/2000/09/xmldsig#\"><ds:Signature><ds:SignatureValue>SECRET SIGNATURE</ds:SignatureValue></ds:Signature></signatures>"

    m =
      metadata(
        pack(
          members() ++
            [
              {~c"META-INF/encryption.xml", encrypted},
              {~c"META-INF/signatures.xml", signed},
              {~c"META-INF/rights.xml", "SECRET RIGHTS"},
              {~c"META-INF/license.lcpl", "SECRET LICENSE"}
            ]
        )
      )

    assert m.security.encryption_present
    assert m.security.signatures_present and m.security.signature_count == 1

    assert m.security.rights_present and m.security.lcp_license_present and
             m.security.drm_indicator

    assert [%{part: "OPS/nav.xhtml", algorithm: "http://www.w3.org/2001/04/xmlenc#aes128-cbc"}] =
             m.security.encrypted_resources

    assert {"OPS/nav.xhtml", :encrypted_epub_part} in m.warnings
    refute m.complete
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET SIGNATURE"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET RIGHTS"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET LICENSE"
  end

  test "malformed XML, DTD and oversized package parts degrade safely" do
    for {body, warning} <- [
          {"<!DOCTYPE package [<!ENTITY x SYSTEM \"file:///etc/passwd\">]><package>&x;</package>",
           :incomplete_xml},
          {"<package xmlns=\"#{@opf}\" version=\"3.0\"><metadata>", :incomplete_xml},
          {:binary.copy("a", 9 * 1024 * 1024), :zip_part_limit}
        ] do
      m = metadata(members() |> replace(~c"OPS/book.opf", fn _ -> body end) |> pack())
      refute m.complete
      assert {"OPS/book.opf", warning} in m.warnings
      refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "file:///etc/passwd"
    end
  end

  test "existing incomplete fixture, exact mimetype and truncated archive compatibility" do
    m = metadata(File.read!("priv/test.epub"))
    refute m.complete
    assert m.rootfile_count == 1
    assert m.packages == [nil]
    assert FormatParser.parse(pack([{~c"note.txt", "application/epub+zip"}])).format == :zip

    assert FormatParser.parse(
             pack([{~c"mimetype", "application/epub+zip "}, {~c"note.txt", "dummy"}])
           ).format != :epub

    truncated = binary_part(fixture(3), 0, byte_size(fixture(3)) - 22)
    assert FormatParser.parse(truncated).format == :epub
    refute metadata(truncated).complete
  end

  test "oversized manifest descriptor collection retains the count and emits a limit warning" do
    items =
      Enum.map_join(1..4100, fn n ->
        "<item id=\"extra#{n}\" href=\"https://example.invalid/#{n}.png\" media-type=\"image/png\"/>"
      end)

    m =
      metadata(
        members()
        |> replace(~c"OPS/book.opf", &String.replace(&1, "</manifest>", items <> "</manifest>"))
        |> pack()
      )

    assert m.primary_package.manifest_count == 4103
    assert length(m.primary_package.manifest) == 4096
    assert {"OPS/book.opf", :epub_descriptor_limit} in m.warnings
    refute m.complete
  end
end
