defmodule FormatParser.DocumentPackageXMLTest do
  use ExUnit.Case, async: true
  alias FormatParser.Document.{EPUBXML, ODFPackage, OPC, OPCZIP}

  defp zip(files) do
    {:ok, {_, binary}} = :zip.create(~c"synthetic.zip", files, [:memory])
    assert {:ok, package} = OPCZIP.open(binary)
    package
  end

  defp starts({:start, path, _attrs}, acc), do: [path | acc]
  defp starts(_, acc), do: acc

  test "shared XML transaction retains namespace paths, selected-part read costs and warnings" do
    package = zip([{~c"part.xml", "<root xmlns='urn:example'><child/></root>"}])

    assert {[[{"child", "urn:example"}, {"root", "urn:example"}], [{"root", "urn:example"}]],
            after_read} =
             OPC.xml(package, "part.xml", [], &starts/2)

    assert after_read.reads_remaining == 2047
    assert after_read.budget == 33_554_368
    assert after_read.warnings == []

    malformed = zip([{~c"part.xml", "<root><child>"}])

    assert {[[{"child", nil}, {"root", nil}], [{"root", nil}]], partial} =
             OPC.xml(malformed, "part.xml", [], &starts/2)

    assert partial.warnings == [{"part.xml", :incomplete_xml}]
  end

  test "missing or unreadable XML never invokes the preprocessor or creates duplicate warnings" do
    package = zip([{~c"part.xml", "<root/>"}])
    never = fn _ -> flunk("preprocessor must not run") end

    assert {[:initial], ^package} = OPC.xml(package, "missing.xml", [:initial], &starts/2, never)

    assert {[:initial], limited} =
             OPC.xml(%{package | budget: 0}, "part.xml", [:initial], &starts/2, never)

    assert limited.warnings == [{"part.xml", :zip_part_limit}]
    assert limited.reads_remaining == 2047
    assert limited.budget == 0

    assert {[:initial], exhausted} =
             OPC.xml(%{package | reads_remaining: 0}, "part.xml", [:initial], &starts/2, never)

    assert exhausted.warnings == [{"part.xml", :zip_read_limit}]
    assert exhausted.reads_remaining == 0
    assert exhausted.budget == 33_554_432
  end

  test "OPC retains case-insensitive lookup while ODF and EPUB require an exact member" do
    package = zip([{~c"PART.XML", "<root/>"}])
    assert {[[{"root", nil}]], valid} = OPC.xml(package, "part.xml", [], &starts/2)
    assert valid.warnings == []

    assert {[], ^package} = ODFPackage.xml(package, "part.xml", [], &starts/2)
    assert {[], required} = ODFPackage.xml(package, "part.xml", [], &starts/2, true)
    assert required.warnings == [{"part.xml", :missing_odf_part}]
    assert required.reads_remaining == 2048

    assert {[], missing} = EPUBXML.read(package, "part.xml", [], &starts/2)
    assert missing.warnings == [{"part.xml", :missing_epub_part}]
    assert missing.reads_remaining == 2048
  end

  test "ODF and EPUB declared encryption takes precedence over presence and selected-part read" do
    package =
      zip([{~c"part.xml", "<root/>"}]) |> Map.put(:encrypted_parts, ["part.xml", "missing.xml"])

    for path <- ["part.xml", "missing.xml"] do
      assert {[:initial], odf} = ODFPackage.xml(package, path, [:initial], &starts/2, true)
      assert odf.warnings == [{path, :encrypted_odf_part}]
      assert odf.budget == 33_554_432 and odf.reads_remaining == 2048
      assert {[:initial], epub} = EPUBXML.read(package, path, [:initial], &starts/2, :nav)
      assert epub.warnings == [{path, :encrypted_epub_part}]
      assert epub.budget == 33_554_432 and epub.reads_remaining == 2048
    end
  end

  test "only EPUB navigation accepts its known inert doctypes" do
    nav = "<!DOCTYPE html><html xmlns='http://www.w3.org/1999/xhtml'/>"

    ncx =
      "<!DOCTYPE ncx PUBLIC '-//NISO//DTD ncx 2005-1//EN' 'http://www.daisy.org/z3986/2005/ncx-2005-1.dtd'><ncx/>"

    attack = "<!DOCTYPE root [<!ENTITY x SYSTEM 'file:///does-not-exist'>]><root>&x;</root>"
    package = zip([{~c"nav.xml", nav}, {~c"ncx.xml", ncx}, {~c"bad.xml", attack}])

    assert {[[{"html", "http://www.w3.org/1999/xhtml"}]], nav_read} =
             EPUBXML.read(package, "nav.xml", [], &starts/2, :nav)

    assert nav_read.warnings == []
    assert {[[{"ncx", nil}]], ncx_read} = EPUBXML.read(package, "ncx.xml", [], &starts/2, :ncx)
    assert ncx_read.warnings == []

    for {path, mode} <- [
          {"nav.xml", :strict},
          {"ncx.xml", :nav},
          {"bad.xml", :strict},
          {"bad.xml", :nav},
          {"bad.xml", :ncx}
        ] do
      assert {[], rejected} = EPUBXML.read(package, path, [], &starts/2, mode)
      assert rejected.warnings == [{path, :incomplete_xml}]
    end

    assert {[], rejected} = ODFPackage.xml(package, "nav.xml", [], &starts/2)
    assert rejected.warnings == [{"nav.xml", :incomplete_xml}]
  end

  test "shared mimetype layout check requires exact case, first stored entry, no extra field or descriptor" do
    for fixture <- ["priv/test-generated-epub3.epub", "priv/test-generated-metadata.odt"] do
      assert {:ok, package} = OPCZIP.open(File.read!(fixture))
      assert OPCZIP.stored_mimetype_first?(package)

      entry = package.entries["mimetype"]

      for change <- [%{name: "MIMETYPE"}, %{offset: 1}, %{method: 8}, %{flags: 8}] do
        invalid = put_in(package, [:entries, "mimetype"], Map.merge(entry, change))
        refute OPCZIP.stored_mimetype_first?(invalid)
      end

      # ZIP local-header extra-field length is at byte 28.
      <<before::binary-28, 0::little-16, rest::binary>> = package.file
      invalid = %{package | file: before <> <<1::little-16>> <> rest}
      refute OPCZIP.stored_mimetype_first?(invalid)
    end
  end
end
