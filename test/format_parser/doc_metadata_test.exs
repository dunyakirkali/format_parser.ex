defmodule FormatParser.DOCMetadataTest do
  use ExUnit.Case, async: true
  alias FormatParser.Document.CFB
  @v4_sector 4096
  @directory 8192
  @mini_fat 12_288
  @mini_root 16_384
  @word 20_480
  @free 0xFFFFFFFF
  @eoc 0xFFFFFFFE
  @fat 0xFFFFFFFD
  @dif 0xFFFFFFFC

  defp old, do: File.read!("priv/test.doc")
  defp generated, do: File.read!("priv/test-generated-metadata.doc")
  defp v4, do: File.read!("priv/test-generated-cfb-v4.doc")
  defp metadata(file), do: FormatParser.parse(file).intrinsics

  defp patch(binary, offset, data) do
    size = byte_size(data)
    <<before::binary-size(offset), _::binary-size(size), after_data::binary>> = binary
    before <> data <> after_data
  end

  defp u32(binary, offset) do
    <<n::little-32>> = binary_part(binary, offset, 4)
    n
  end

  defp dir_offset(index), do: @directory + index * 128
  defp mini_position(binary, index), do: @mini_root + u32(binary, dir_offset(index) + 116) * 64

  test "existing Word 2002 fixture: independent CFB/FIB, timestamps, cached and section metadata" do
    parsed = FormatParser.parse(old())
    assert parsed.format == :doc and parsed.nature == :document
    m = parsed.intrinsics
    assert m.complete and m.warnings == []
    assert m.container.version == 3 and m.container.sector_size == 512
    assert m.container.stream_count == 11 and m.container.storage_count == 2
    assert m.fib.format_version == :word2002 and m.fib.table_stream == "1Table"
    assert m.fib.meaningful_bytes == 85_601
    assert m.fib.character_positions.main == 6244 and m.fib.character_positions.textboxes == 43
    assert m.properties.summary.created.value.utc == ~U[2017-08-02 09:09:18.006951Z]
    assert m.properties.summary.last_saved.value.utc == nil
    assert m.tables.document_properties.statistics.words == 913
    assert m.tables.document_properties.statistics.pages == 4
    assert m.tables.document_properties.statistics.paragraphs == 40
    assert m.tables.structure_counts.styles == 27 and m.tables.structure_counts.fonts == 13
    assert m.tables.section_count == 1

    assert [%{attributes: %{page_width: %{twips: 11_906}, page_height: %{twips: 16_838}}}] =
             m.tables.sections

    assert m.security.embedded_objects_indicated and not m.security.macros_present
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "package_stream"
  end

  test "textutil-generated real DOC metadata confirmed by textutil and olefile" do
    m = metadata(generated())
    assert m.warnings == [:nonconformant_cfb_fat_marker]
    assert m.fib.format_version == :word97 and m.fib.character_positions.main == 53
    assert m.properties.summary.title.value == "Synthetic Legacy Word"
    assert m.properties.summary.author.value == "Example Author"
    assert m.properties.summary.subject.value == "Parser metadata"
    assert m.properties.summary.keywords.value == "testing, documents"
    assert m.tables.section_count == 1

    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~
             "Two lines, no private text"
  end

  test "independent CFB v4 regular and mini streams, typed metadata, explicit geometry and security" do
    m = metadata(v4())
    assert m.complete and m.container.version == 4 and m.container.sector_size == 4096
    assert m.container.mini_sector_size == 64
    assert m.fib.format_version == :word97 and m.fib.table_stream == "0Table"
    assert m.fib.character_positions.main == 80
    assert m.properties.summary.title.value == "Café synthetic"
    assert m.properties.summary.word_count.value == 17
    assert m.properties.summary.created.value.utc == ~U[2025-01-02 03:04:05.000000Z]
    assert m.properties.summary.total_edit_time.value.seconds == 9.0
    assert m.properties.document_summary.company.value == "Example Co"
    assert m.properties.custom[2] == %{id: 2, name: "Count", type: 3, value: 42}
    assert m.properties.custom[3].value == "Dünya"
    assert m.properties.custom[4].value == true
    assert m.properties.custom[5].value.local == ~N[1900-01-01 06:00:00.000000]
    assert m.properties.custom[6].value.opaque
    assert m.properties.custom[7].value == "Türkçe"
    assert m.properties.summary.thumbnail.value.opaque
    assert m.security.read_only_enforced and m.security.read_only_recommended
    assert m.security.document_protection.form_protection
    assert m.security.macros_present and m.security.embedded_objects_indicated
    assert m.security.digital_signature_present
    assert m.tables.structure_counts.footnote_refs == 1
    assert m.tables.structure_counts.main_field_markers == 2
    assert m.tables.structure_counts.list_table == 1 and m.tables.structure_counts.fonts == 2
    assert m.tables.document_properties.statistics.exact_counts
    assert m.tables.document_properties.statistics.words == 17

    assert [
             %{
               attributes: %{
                 page_width: %{points: 612.0},
                 page_height: %{points: 792.0},
                 left_margin: %{points: 72.0},
                 columns: 2
               }
             }
           ] = m.tables.sections

    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "PAYLOAD!"
  end

  test "encrypted XOR and non-XOR FIBs never interpret protected table data or verifier" do
    for flags <- [0x1500, 0x9500] do
      m = metadata(v4() |> patch(@word + 10, <<flags::little-16>>) |> patch(@word + 14, "KEY!"))
      assert m.security.encrypted
      assert m.security.obfuscated == (flags == 0x9500)
      refute m.complete
      assert m.tables == %{}
      assert :encrypted_word_document in m.warnings
      assert m.properties.summary.title.value == "Café synthetic"
      refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "KEY!"
    end
  end

  test "invalid signature, truncated root, CFB directory/tree cycles and non-DOC root discrimination" do
    no_word = :unicode.characters_to_binary("Workbook", :utf8, {:utf16, :little}) <> <<0, 0>>

    renamed =
      patch(
        v4(),
        dir_offset(1),
        <<no_word::binary, 0::size((64 - byte_size(no_word)) * 8), byte_size(no_word)::little-16>>
      )

    assert FormatParser.parse(renamed) == {:error, "Unknown"}

    for file <- [
          binary_part(v4(), 0, 400),
          patch(v4(), 4, <<0, 0, 0, 0>>),
          patch(v4(), 30, <<31::little-16>>),
          patch(v4(), dir_offset(0) + 76, <<0::little-32>>),
          patch(v4(), dir_offset(1) + 68, <<1::little-32>>),
          patch(v4(), @word, <<0, 0>>),
          patch(v4(), @v4_sector + 4 * 4, <<4::little-32>>),
          patch(v4(), dir_offset(1) + 120, <<0xFFFFFFFFFFFFFFF0::little-64>>)
        ] do
      assert FormatParser.parse(file) == {:error, "Unknown"}
    end
  end

  test "miniFAT cycle, stream overlap, invalid property directory and oversized properties are warnings" do
    start = u32(v4(), dir_offset(3) + 116)
    m = metadata(patch(v4(), @mini_fat + start * 4, <<start::little-32>>))
    assert m.properties.summary == %{}
    refute m.complete
    assert m.properties.custom[2].value == 42

    # Alias SummaryInformation to DocumentSummaryInformation; FMTID and stream
    # ownership checks prevent either set being accepted as the wrong stream.
    duplicate = binary_part(v4(), dir_offset(4) + 116, 12)
    m = metadata(patch(v4(), dir_offset(3) + 116, duplicate))
    assert m.properties.summary == %{} and m.properties.custom == %{}
    assert :unexpected_oleps_set in m.warnings
    assert {<<5, "DocumentSummaryInformation">>, :overlapping_cfb_stream} in m.warnings

    pos = mini_position(v4(), 3)
    m = metadata(patch(v4(), pos + 44, <<0xFFFFFFFF::little-32>>))
    assert :invalid_oleps_set_directory in m.warnings and m.properties.summary == %{}

    section = pos + u32(v4(), pos + 44)
    m = metadata(patch(v4(), section + 4, <<0xFFFFFFFF::little-32>>))
    assert :invalid_oleps_set in m.warnings
  end

  test "damaged FIB/table offsets preserve recognized DOC with bounded partial metadata" do
    m = metadata(patch(v4(), @word + 152, <<0xFFFF::little-16>>))
    refute m.complete
    assert :unsupported_or_truncated_word_fib in m.warnings
    assert m.tables == %{} and m.properties.summary.title.value == "Café synthetic"

    m = metadata(patch(v4(), @word + 154 + 31 * 8, <<0xFFFFFFFF::little-32>>))
    assert {:document_properties, :invalid_word_table_range} in m.warnings
    assert m.tables.document_properties == %{}
    assert m.tables.section_count == 1

    # fcSepx at section SED + 2. Table stream begins at mini root offset 0.
    m = metadata(patch(v4(), @mini_root + 110, <<0x7FFFFFFF::little-32>>))
    assert :invalid_word_section_properties in m.warnings
    assert [%{attributes: %{}}] = m.tables.sections
  end

  test "DIFAT extension on a v3 sparse file, plus corrupted DIFAT chain" do
    {file, dif_id} = extended_difat(generated())
    m = metadata(file)
    assert m.complete
    assert m.container.fat_sector_count == 110 and m.container.difat_sector_count == 1
    assert m.properties.summary.title.value == "Synthetic Legacy Word"
    bad = patch(file, (dif_id + 1) * 512 + 508, <<dif_id::little-32>>)
    assert FormatParser.parse(bad) == {:error, "Unknown"}
  end

  test "custom dictionary truncation and version override do not reconstruct missing data" do
    # Locate custom property dictionary from its distinct FMTID and relative offset.
    file = v4()
    pos = mini_position(file, 4)
    custom_offset = pos + u32(file, pos + 64)
    dictionary_offset = custom_offset + u32(file, custom_offset + 12)
    m = metadata(patch(file, dictionary_offset, <<0xFFFFFFFF::little-32>>))
    assert :invalid_oleps_dictionary in m.warnings
    assert m.properties.custom[2].name == "property_2"
    assert m.properties.custom[2].value == 42

    # nFibNew overrides base nFib when a bounded count and new version are present.
    offset = @word + 154 + 93 * 8
    m = metadata(patch(v4(), offset, <<1::little-16, 0xD9::little-16>>))
    assert m.fib.version == 0xD9 and m.fib.base_version == 0xC1
    assert m.fib.format_version == :word2000

    m = metadata(patch(v4(), @word + 2, <<0x65::little-16>>))
    assert :unsupported_word_fib_version in m.warnings
    assert m.tables == %{}
  end

  test "deterministic malformed CFB headers, directory, FAT and Word data stay bounded" do
    :rand.seed(:exsss, {42, 17, 91})
    file = v4()

    for _ <- 1..128 do
      pos = :rand.uniform(byte_size(file) - 4) - 1
      mutated = patch(file, pos, <<:rand.uniform(0xFFFFFFFF)::little-32>>)

      case FormatParser.parse(mutated) do
        %FormatParser.Document{format: :doc, intrinsics: m} -> assert is_boolean(m.complete)
        {:error, "Unknown"} -> :ok
        other -> flunk("unexpected format: #{inspect(other)}")
      end
    end
  end

  test "CFB random access reads across sector boundaries and refuses oversized and out-of-range data" do
    {:ok, cfb} = CFB.open(old())
    {:ok, view} = CFB.stream(cfb, "WordDocument")
    slice = CFB.read(view, 500, 1400)
    assert byte_size(slice) == 1400
    # Independently extracted WordDocument via Python olefile 0.47.
    assert Base.encode16(:crypto.hash(:sha256, slice), case: :lower) ==
             "6b42e5a7084829f84884c278aab5d5e70ce1b3f24eedd481c1642ccb38673893"

    assert CFB.read(view, view.item.size - 2, 3) == nil
    assert CFB.read(view, 0, 9 * 1024 * 1024) == nil
    assert CFB.read(view, -1, 1) == nil
    assert CFB.stream(cfb, "package_stream") == {:error, :missing_cfb_stream}
  end

  defp extended_difat(file) do
    old_count = div(byte_size(file), 512) - 1
    old_fat = u32(file, 76)
    new_ids = Enum.to_list(old_count..(old_count + 108))
    dif_id = old_count + 109
    ids = [old_fat | new_ids]
    old = binary_part(file, (old_fat + 1) * 512, 512)
    fat = old <> :binary.copy(<<@free::little-32>>, 109 * 128)
    fat = Enum.reduce(ids, fat, &patch(&2, &1 * 4, <<@fat::little-32>>))
    fat = patch(fat, dif_id * 4, <<@dif::little-32>>)
    <<first::binary-512, remaining::binary>> = fat
    {header_ids, [last]} = Enum.split(ids, 109)
    header = for id <- header_ids, into: "", do: <<id::little-32>>

    file =
      file
      |> patch(44, <<110::little-32>>)
      |> patch(68, <<dif_id::little-32, 1::little-32>>)
      |> patch(76, header)
      |> patch((old_fat + 1) * 512, first)

    difat = <<last::little-32>> <> :binary.copy(<<@free::little-32>>, 126) <> <<@eoc::little-32>>
    # Fill remaining free sectors so exactly 110 FAT sectors are needed.
    extra = :binary.copy(<<0>>, (13_955 - dif_id - 1) * 512)
    {file <> remaining <> difat <> extra, dif_id}
  end
end
