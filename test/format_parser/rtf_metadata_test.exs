defmodule FormatParser.RTFMetadataTest do
  use ExUnit.Case, async: true

  defp metadata(body), do: FormatParser.parse(body).intrinsics

  test "existing Word RTF extracts only metadata and actual structure" do
    m = metadata(File.read!("priv/test.rtf"))
    assert m.complete and m.version == 1

    assert m.properties == %{
             "title" => "This is a test RTF",
             "author" => "Nate",
             "operator" => "Nate",
             "generator" => "Microsoft Word 11.0.6113;"
           }

    assert m.statistics["version"] == 2
    assert m.header["ansicpg"] == 1252
    assert m.table_counts["fonts"] == 29 and m.table_counts["colors"] == 17
    assert m.table_counts["list"] == 1 and m.table_counts["listlevel"] == 9
    assert m.table_counts["listoverride"] == 1
    assert m.structure["row"] == 2 and m.structure["cell"] == 6 and m.structure["footnote"] == 1
    assert [%{name: "Times New Roman"}, %{name: "Arial"} | _] = m.fonts

    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~
             "This is the actual content of the footnote"
  end

  test "independent textutil RTF fixture matches title author subject and keywords" do
    file = File.read!("priv/test-generated-metadata.rtf")
    parsed = FormatParser.parse(file)
    assert parsed.format == :rtf and parsed.nature == :document
    m = parsed.intrinsics
    assert m.complete

    assert m.properties == %{
             "title" => "Synthetic RTF",
             "author" => "Example Author",
             "subject" => "Parser metadata",
             "keywords" => "testing, documents"
           }

    assert m.structure["par"] == 2
    assert [%{name: "Helvetica-Light"}] = m.fonts
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "Second line"
  end

  test "RTF escapes, Unicode surrogate pair, fallback scope and codepage runs" do
    m =
      metadata(~S"""
      {\rtf1\ansi\ansicpg1252\uc1
      {\info{\title Caf\'e9 \{x\} \\ \u-10179?\u-8704?}
      {\author A{\uc2\u945??}B\u946?}
      {\company {\ansicpg1254 K\'fdrkal\'fd}}
      {\subject {\ansicpg65001 \ 'ignored}\u8364?}
      {\keywords {\ansicpg65001 \'c3\'a9}}
      {\doccomm A{\*\unknown SECRET}B}}
      BODY SECRET}
      """)

    assert m.complete
    assert m.properties["title"] == "Café {x} \\ 😀"
    assert m.properties["author"] == "AαBβ"
    assert m.properties["company"] == "Kırkalı"
    assert m.properties["keywords"] == "é"
    assert m.properties["doccomm"] == "AB"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET"
  end

  test "info dates and canonical nested user properties, no linked value retrieval" do
    m =
      metadata(~S"""
      {\rtf1\ansi
      {\info{\title Doc}{\author Person}{\manager Manager}{\company Co}{\category Example}
      {\creatim\yr2025\mo12\dy1\hr3\min4\sec5}{\revtim\yr2025\mo99\dy1}
      {\version2}\nofpages3\nofwords200\nofchars1000\nofcharsws840\edmins5}
      {\*\userprops
        {{\propname Count}\proptype3{\staticval 42}}
        {{\propname Approved}\proptype11{\staticval -1}}
        {{\propname Rating}\proptype5{\staticval 1.5}}
        {{\propname Date}\proptype64{\staticval 2025-12-01T03:04:05}}
        {{\propname Linked}\proptype30{\staticval cached}{\linkval SECRET LINK}}
        {{\propname Unknown}\proptype99{\staticval SECRET VALUE}}}
      {\*\generator Independent Writer;}
      body}
      """)

    assert m.complete
    assert m.dates["creatim"].local == ~N[2025-12-01 03:04:05]
    assert m.dates["revtim"].local == nil
    assert m.statistics["nofpages"] == 3 and m.statistics["nofwords"] == 200
    assert m.statistics["version"] == 2 and m.statistics["edmins"] == 5
    assert m.properties["generator"] == "Independent Writer;"
    assert m.custom_property_count == 6

    assert Enum.map(m.custom_properties, & &1.value) == [
             42,
             true,
             1.5,
             ~N[2025-12-01 03:04:05],
             "cached",
             nil
           ]

    assert Enum.at(m.custom_properties, 4).linked
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET"
  end

  test "layout sections font style color list and protection metadata" do
    m =
      metadata(~S"""
      {\rtf1\ansi\deff0
      {\fonttbl{\f0\froman\fcharset0 Arial;}{\f1\fswiss\fcharset162 K\'fdrkal\'fd;}}
      {\colortbl;\red1\green2\blue3;}
      {\stylesheet{\s0 Normal;}{\*\cs2\sbasedon0 Character;}}
      {\*\listtable{\list{\listlevel\levelnfc0{\leveltext SECRET LIST;}}\listid7}}
      {\*\listoverridetable{\listoverride\listid7\ls1}}
      {\*\revtbl{SECRET AUTHOR;}{SECOND AUTHOR;}}
      \paperw12240\paperh15840\margl1440\margr1440\formprot\revtrack
      {\*\passwordhash SECRET HASH}
      \sectd\cols2\pgwsxn12000 content\par\sect
      \sectd\cols1\pgwsxn13000 next\par}
      """)

    assert m.complete
    assert m.page_geometry["paperw"] == %{twips: 12_240, points: 612.0}
    assert m.security["formprot"] and m.security["passwordhash_present"]

    assert [
             %{attributes: %{"cols" => 2, "pgwsxn" => 12_000}},
             %{attributes: %{"cols" => 1, "pgwsxn" => 13_000}}
           ] = m.sections

    assert [%{name: "Arial"}, %{name: "Kırkalı"}] = m.fonts
    assert [%{name: "Normal"}, %{name: "Character"}] = m.styles
    assert m.colors == [%{}, %{"red" => 1, "green" => 2, "blue" => 3}]
    assert m.table_counts["listlevel"] == 1 and m.table_counts["listoverride"] == 1
    assert m.table_counts["revision_authors"] == 2
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECOND AUTHOR"
  end

  test "pictures, binary bytes, objects, fields and ignored destinations are inert" do
    m =
      metadata(~S"""
      {\rtf1\ansi
      {\info{\title Original}}
      {\*\unknown{\info{\title FORGED}}\paperw999\par}
      {\pict\pngblip\picw3\pich4\picwgoal60\bin5 {\}x{}
      {\*\shppict{\pict\jpegblip\picw5\pich6 abcd}}
      {\object\objemb\objw100{\*\objdata SECRET OBJECT}{\result SECRET RESULT}}
      {\field{\*\fldinst HYPERLINK "SECRET URL"}{\fldrslt SECRET FIELD\par}}
      {\header SECRET HEADER\par}{\footnote SECRET NOTE\par}{\annotation SECRET COMMENT}
      \trowd\intbl body\cell row\cell\row\revised\par}
      """)

    assert m.complete
    assert m.properties["title"] == "Original"
    assert m.binary_bytes == 5
    assert m.picture_object_count == 3

    assert [
             %{
               kind: "pict",
               attributes: %{"pngblip" => true, "picw" => 3, "pich" => 4, "picwgoal" => 60}
             },
             %{kind: "pict", attributes: %{"jpegblip" => true, "picw" => 5, "pich" => 6}},
             %{kind: "object", attributes: %{"objemb" => true, "objw" => 100}}
           ] = m.pictures_and_objects

    assert m.structure["field"] == 1 and m.structure["footnote"] == 1
    assert m.structure["annotation"] == 1 and m.structure["header"] == 1
    assert m.structure["row"] == 1 and m.structure["cell"] == 2 and m.structure["par"] == 1
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "SECRET"
    refute inspect(m, limit: :infinity, printable_limit: :infinity) =~ "FORGED"
    refute Map.has_key?(m.layout, "paperw")
  end

  test "malformed root, binary length, escapes, control words, depth, trailing bytes" do
    assert FormatParser.parse(~S({\rtf10 foo})) == {:error, "Unknown"}

    for {body, warning} <- [
          {~S({\rtf1 {\info{\title open}), :truncated_rtf_group},
          {~S({\rtf1\bin-1 foo}), :invalid_or_truncated_rtf_binary},
          {~S({\rtf1\bin999 foo}), :invalid_or_truncated_rtf_binary},
          {~S({\rtf1\'gg}), :invalid_rtf_hex},
          {~S({\rtf1\paperw99999999999}), :rtf_control_limit},
          {~S({\rtf1) <> <<92>> <> String.duplicate("x", 65) <> "}", :rtf_control_limit},
          {~S({\rtf1) <> String.duplicate("{", 128) <> String.duplicate("}", 129),
           :rtf_depth_limit},
          {~S({\rtf1 body}) <> "extra", :trailing_rtf_data}
        ] do
      m = metadata(body)
      refute m.complete
      assert warning in m.warnings
    end
  end

  test "unpaired surrogates, unsupported byte codepage and control-token fallback are safe" do
    m =
      metadata(
        ~S({\rtf1\ansi{\info{\title A\uc0\u-10179\u65 B}{\author {\ansicpg932 \'82\'a0}}{\subject \uc2\u945\emdash\bin3 xyzEND}}})
      )

    assert m.properties["title"] == "A�AB"
    assert m.properties["author"] == "��"
    assert m.properties["subject"] == "αEND"
    assert :unsupported_rtf_codepage in m.warnings
  end

  test "token cap and deterministic malformed streams do not escape the recognized parser" do
    m = metadata(~S({\rtf1) <> String.duplicate(~S(\par), 1_000_000) <> "}")
    refute m.complete
    assert :rtf_token_limit in m.warnings
    assert m.structure["par"] < 1_000_000

    :rand.seed(:exsss, {17, 29, 42})

    for _ <- 1..128 do
      body = for _ <- 1..128, into: "", do: <<:rand.uniform(256) - 1>>
      parsed = FormatParser.parse(~S({\rtf1 ) <> body <> "}")
      assert parsed.format == :rtf
    end
  end

  test "metadata and descriptor bounds, all prefixes and large binary run" do
    m = metadata(~S({\rtf1{\info{\title ) <> String.duplicate("x", 16_385) <> "}}}")
    refute m.complete
    assert :rtf_metadata_text_limit in m.warnings
    assert byte_size(m.properties["title"]) <= 16_384

    m = metadata(~S({\rtf1{\colortbl) <> String.duplicate(";", 8200) <> "}}")
    assert :rtf_descriptor_limit in m.warnings
    assert :rtf_color_limit in m.warnings
    assert length(m.colors) == 1024

    m = metadata(~S({\rtf1\bin33554432 ) <> :binary.copy(<<0>>, 32 * 1024 * 1024) <> "}")
    refute m.complete
    assert :rtf_byte_limit in m.warnings

    fixture = File.read!("priv/test-generated-metadata.rtf")

    for size <- 6..byte_size(fixture) do
      assert FormatParser.parse(binary_part(fixture, 0, size)).format == :rtf
    end
  end
end
