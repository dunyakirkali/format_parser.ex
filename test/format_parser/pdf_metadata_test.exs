defmodule FormatParser.PDFMetadataTest do
  use ExUnit.Case, async: true

  defp fixture(name), do: File.read!("priv/test-generated-#{name}.pdf")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  test "classic and compressed object streams give equivalent document metadata" do
    for name <- ["metadata", "object-streams"] do
      m = metadata(fixture(name))
      assert m.page_count == 2
      assert m.page_count_source == :page_tree
      assert m.complete
      assert m.cross_reference.complete
      assert m.version == "1.7"
      assert m.info.title == "Example PDF"
      assert m.info.subject == "Test (literal) A"
      assert m.info.custom == %{"Custom" => "Example"}
      assert m.info.creation_date.utc == ~U[2026-01-02 11:30:45Z]
      assert m.info.modification_date.precision == :month
      assert m.info.modification_date.utc == nil
      assert m.catalog.language == "en-US"
      assert m.catalog.marked
      assert m.catalog.viewer_preferences["DisplayDocTitle"]
      assert m.xmp.properties["dc:title"] == [%{value: "Example PDF", language: "x-default"}]
      assert m.xmp.properties["pdfaid:part"] == [%{value: "2", language: nil}]
      assert m.xmp.complete

      assert [
               %{rotation_degrees: 90, width_points: 752, height_points: 592},
               %{user_unit: 2, width_points: 400, height_points: 600}
             ] = m.pages

      assert [%{type: "Tx", name: "Example field", has_value: true}] = m.forms.fields

      assert [%{filename: "example.txt", mime_type: "text/plain", declared_size: 20}] =
               m.attachments.files

      refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "NOT RETURNED"
      refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "synthetic attachment"
    end
  end

  test "encrypted structural metadata, without decrypting strings or streams" do
    m = metadata(fixture("encrypted"))
    assert m.encrypted
    assert m.encryption.revision == 6
    assert m.encryption.version == 5
    assert m.encryption.key_length_bits == 256
    assert m.encryption.crypt_filters["StdCF"].method == "AESV3"
    assert m.page_count == 2
    assert m.info == nil and m.xmp == nil
    assert [%{name: nil, has_value: true}] = m.forms.fields
    assert [%{filename: nil, declared_size: 20}] = m.attachments.files
  end

  test "incremental update takes new object and trailer values, never resurrects free objects" do
    file = fixture("metadata")
    [_, previous] = Regex.run(~r/startxref\n(\d+)/, file)
    obj = "6 0 obj\n<< /Title (Updated) >>\nendobj\n"
    xref = byte_size(file) + byte_size(obj)
    offset = file |> byte_size() |> Integer.to_string() |> String.pad_leading(10, "0")

    update =
      "xref\n6 1\n#{offset} 00000 n \n9 1\n0000000000 00001 f \ntrailer\n<< /Size 11 /Prev #{previous} >>\nstartxref\n#{xref}\n%%EOF\n"

    m = metadata(file <> obj <> update)
    assert m.info.title == "Updated"
    assert m.page_count == 2
    assert length(m.cross_reference.revisions) == 2
    assert m.attachments.files == []
    assert {:unresolved_object, 9, 0} in m.warnings
  end

  test "existing linearized fixture retains page count" do
    m = metadata(File.read!("priv/pdf/test.pdf"))
    assert m.page_count == 1
    assert m.linearized.page_count == 1
    assert m.cross_reference.complete
    assert m.info.title == "This is a test PDF file"
  end

  test "truncation, invalid xref and empty identifying header degrade safely" do
    file = fixture("metadata")

    for size <- [4, 8, 24, 128, div(byte_size(file), 2), byte_size(file) - 30] do
      m = metadata(binary_part(file, 0, size))
      refute m.complete
    end

    refute metadata("%PDF-1.7\nstartxref\n9000000000000\n%%EOF\n").complete
  end

  test "malformed page tree cycles and invalid stream lengths are bounded" do
    file = fixture("metadata")
    cycle = :binary.replace(file, "/Kids [3 0 R 4 0 R]", "/Kids [2 0 R 4 0 R]")
    m = metadata(cycle)
    assert m.page_count == 2
    assert m.page_count_source == :declared_page_tree
    assert :page_tree_cycle in m.warnings
    refute m.page_tree.complete

    [length] = Regex.run(~r/Length \d+ \/Type \/Metadata/, file)
    wrong = Regex.replace(~r/\d+/, length, fn n -> String.duplicate("9", byte_size(n)) end)
    m = metadata(:binary.replace(file, length, wrong))
    assert m.page_count == 2
    assert m.xmp == nil
    refute m.complete
  end

  test "signature descriptors and action presence are inert" do
    file = fixture("metadata")
    [_, previous] = Regex.run(~r/startxref\n(\d+)/, file)

    obj =
      "8 0 obj\n<< /Type /Annot /Subtype /Widget /FT /Sig /T (Signed) /V << /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 32 64 128] /Contents <BADC0FFE> /M (D:20260102000000Z) >> >>\nendobj\n"

    xref = byte_size(file) + byte_size(obj)
    offset = file |> byte_size() |> Integer.to_string() |> String.pad_leading(10, "0")

    update =
      "xref\n8 1\n#{offset} 00000 n \ntrailer\n<< /Size 11 /Prev #{previous} >>\nstartxref\n#{xref}\n%%EOF\n"

    m = metadata(file <> obj <> update)
    assert [%{type: "Sig", name: "Signed"}] = m.forms.fields

    assert [
             %{
               filter: "Adobe.PPKLite",
               subfilter: "adbe.pkcs7.detached",
               byte_range: [0, 32, 64, 128],
               validation: :not_performed,
               contents_present: true
             }
           ] = m.forms.signatures

    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "BADC0FFE"
    refute Map.has_key?(hd(m.forms.signatures), :contents)
    assert :nomatch = :binary.match(:erlang.term_to_binary(m), <<0xBA, 0xDC, 0x0F, 0xFE>>)
  end
end
