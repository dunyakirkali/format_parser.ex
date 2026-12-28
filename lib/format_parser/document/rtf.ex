defmodule FormatParser.Document.RTF do
  @moduledoc """
  Rich Text Format 1.x metadata from a bounded lexical traversal. Retains
  explicit document metadata, declarative layout and structural counts;
  never returns body text, field instructions, object data or picture bytes.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{RTFLexer, RTFText}

  @text_fields ~w(title subject author manager company operator category keywords comment doccomm hlinkbase)
  @date_fields ~w(creatim revtim printim buptim)
  @info_numbers ~w(version vern edmins nofpages nofwords nofchars nofcharsws id)
  @header ~w(ansi mac pc pca ansicpg deff deflang deflangfe adeff)
  @layout ~w(paperw paperh margl margr margt margb gutter facingp landscape widowctrl deftab viewkind viewscale
             pgnstart pgnrestart hyphauto formprot revprot annotprot readprot readonlyrecommended
             protect formshade revtrack revisions)
  @section ~w(pgwsxn pghsxn marglsxn margrsxn margtsxn margbsxn guttersxn lndscpsxn
              headery footery cols colsx titlepg sbknone sbkcol sbkpage sbkeven sbkodd
              pgnstarts pgnrestart pgncont vertalt vertalc vertalj vertalb)
  @body_counts ~w(par line page tab sect row cell nestrow nestcell trowd intbl chftn
                  deleted revised revauth revauthdel)
  @body_groups ~w(pict object field footnote annotation header headerl headerr headerf footer footerl footerr footerf
                  shppict nonshppict shp listtext pntext bkmkstart bkmkend)
  @details ~w(pict object)
  @picture_attrs ~w(picw pich picwgoal pichgoal picscalex picscaley piccropl piccropr piccropt piccropb
                    pngblip jpegblip emfblip wmetafile dibitmap wbitmap macpict pmmetafile wbmbitspixel wbmplanes wbmwidthbytes)
  @object_attrs ~w(objemb objlink objautlink objocx objw objh objscalex objscaley objcropl objcropr objcropt objcropb objupdate objlock)
  @root_tables ~w(info fonttbl colortbl stylesheet listtable listoverridetable revtbl userprops)
  @ignored ~w(generator filetbl revtbl rsidtbl xmlnstbl latentstyles listpicture datastore datafield
              theme fontemb fontfile falt panose fname listname liststylename listlevel leveltext levelnumbers
              fldinst fldrslt objdata objclass objname result objtime pictprop sp sn sv
              footnote annotation atnauthor atnid atrfstart atrfend
              ftnsep ftnsepc ftncn aftnsep aftnsepc aftncn
              header headerl headerr headerf footer footerl footerr footerf
              stylesheet fonttbl colortbl info userprops listtable listoverridetable
              xmlopen xmlclose xmlattrname xmlattrvalue xmlname xmlattr
              nonshppict shppict shp shptxt object pict field
              listtext pntext pn pnseclvl pgdsctbl docvar protecteduser
              password passwordhash protectionhash mhtmltag htmltag htmlrtf linkval
              mailmerge mmath mmathPr mathPr macc mr mrPr mfrac mrad msub msup mssub mssup mssubsup mnum mden mfunc mbox mgroupchr mlimlow mlimupp mbar mf meqarr mphant mdelim mnary themedata colorschememapping datafield
              nextfile windowcaption keycode formfield ffdeftext ffhelptext ffstattext ffname
              template background formfield bkmkstart bkmkend tc xe index)
  @font_attrs ~w(f fcharset fprq cpg fnil froman fswiss fmodern fscript fdecor ftech fbidi)
  @style_attrs ~w(s cs ds ts sbasedon snext slink spriority ssemihidden shidden sunhideused sqformat)
  @max_descriptors 1024
  @max_text 16_384
  @text_budget 262_144

  @doc "Parses a recognized RTF file into document metadata and completeness descriptors."
  @spec parse(binary()) :: Document.t() | {:error, binary()}
  def parse(file) do
    {state, error} = RTFLexer.reduce(file, initial(), &event/2)

    if state.version == 1 do
      state = flush_section(state)
      finish(state, error)
    else
      {:error, file}
    end
  end

  defp initial do
    %{
      frames: [],
      depth: 0,
      version: nil,
      closed: false,
      header: %{"codepage" => 1252},
      properties: %{},
      dates: %{},
      statistics: %{},
      custom: [],
      custom_count: 0,
      user: %{},
      capture: nil,
      text_bytes: 0,
      warnings: MapSet.new(),
      skip: 0,
      layout: %{},
      section: %{},
      sections: [],
      section_count: 0,
      counts: %{},
      table_counts: %{},
      fonts: [],
      styles: [],
      colors: [],
      color: %{},
      font: nil,
      style: nil,
      details: [],
      detail: nil,
      binary_bytes: 0,
      detail_count: 0
    }
  end

  defp frame, do: %{mode: :body, first: true, star: false, uc: 1, codepage: 1252}

  defp event(:open, state) do
    parent = List.first(state.frames) || frame()
    current = %{parent | first: true, star: false}
    %{state | frames: [current | state.frames], depth: state.depth + 1, skip: 0}
  end

  defp event(:close, %{frames: [_ | tail]} = state) do
    state = close_group(state)
    %{state | frames: tail, depth: state.depth - 1, skip: 0, closed: tail == []}
  end

  defp event({:symbol, ?*}, %{frames: [%{first: true} = f | rest]} = state),
    do: %{state | frames: [%{f | star: true} | rest]}

  defp event({:word, "rtf", version}, %{depth: 1, frames: [%{first: true} | _]} = state),
    do: %{set_first(state) | version: version}

  defp event({:word, name, number}, %{frames: [%{first: true} | _]} = state) do
    state = destination(state, name, number)
    word(set_first(state), name, number)
  end

  defp event({:word, _, _}, %{skip: n} = state) when n > 0, do: %{state | skip: n - 1}
  defp event({:word, name, number}, state), do: word(state, name, number)

  defp event({:text, data}, %{skip: n} = state) when n > 0 do
    skip = min(byte_size(data), n)
    <<_::binary-size(skip), rest::binary>> = data
    text(set_first(%{state | skip: n - skip}), rest)
  end

  defp event({:text, _}, %{frames: [%{first: true, star: true} | _]} = state),
    do: state |> change_frame(:mode, :skip) |> set_first()

  defp event({:text, data}, state), do: text(set_first(state), data)

  defp event({:symbol, _}, %{skip: n} = state) when n > 0, do: %{state | skip: n - 1}

  defp event({:symbol, _}, %{frames: [%{first: true, star: true} | _]} = state),
    do: state |> change_frame(:mode, :skip) |> set_first()

  defp event({:symbol, c}, state) when c in [10, 13],
    do: table_word(set_first(state), mode(state), "par", nil)

  defp event({:symbol, c}, state) when c in [123, 125, 92], do: text(set_first(state), <<c>>)
  defp event({:symbol, ?~}, state), do: add_unicode(set_first(state), 0xA0)
  defp event({:symbol, ?_}, state), do: add_unicode(set_first(state), 0x2011)
  defp event({:symbol, ?-}, state), do: add_unicode(set_first(state), 0xAD)
  defp event({:symbol, _}, state), do: set_first(state)

  defp event({:binary, n}, %{frames: [%{first: true, star: true} | _]} = state),
    do: %{
      (state
       |> change_frame(:mode, :skip)
       |> set_first())
      | binary_bytes: state.binary_bytes + n,
        skip: max(state.skip - 1, 0)
    }

  defp event({:binary, n}, state),
    do: %{set_first(state) | binary_bytes: state.binary_bytes + n, skip: max(state.skip - 1, 0)}

  defp event(_, state), do: state

  defp set_first(%{frames: [f | rest]} = state),
    do: %{state | frames: [%{f | first: false} | rest]}

  defp set_first(state), do: state

  defp mode(%{frames: [f | _]}), do: f.mode
  defp mode(_), do: :skip

  defp change_frame(%{frames: [f | rest]} = state, key, value),
    do: %{state | frames: [Map.put(f, key, value) | rest]}

  defp destination(%{frames: [%{mode: :skip} | _]} = state, _, _), do: state

  defp destination(%{depth: 2, frames: [%{mode: :body} | _]} = state, "generator", _),
    do: capture(state, :info, "generator")

  defp destination(%{depth: 2, frames: [%{mode: :body} | _]} = state, name, _)
       when name in @root_tables do
    change_frame(state, :mode, {:table, name})
  end

  defp destination(%{depth: 3, frames: [%{mode: {:table, "info"}} | _]} = state, name, _)
       when name in @text_fields or name in @date_fields do
    capture(state, :info, name)
  end

  defp destination(
         %{depth: depth, frames: [%{mode: {:table, "userprops"}} | _]} = state,
         "propname",
         _
       )
       when depth in 3..4 do
    state |> flush_user() |> capture(:user, "propname")
  end

  defp destination(
         %{depth: depth, frames: [%{mode: {:table, "userprops"}} | _]} = state,
         "staticval",
         _
       )
       when depth in 3..4,
       do: capture(state, :user, "staticval")

  defp destination(
         %{depth: d, frames: [%{mode: {:table, "userprops"}} | _]} = state,
         "linkval",
         _
       )
       when d in 3..4,
       do: state |> put(:user, :linked, true) |> change_frame(:mode, :skip)

  defp destination(%{depth: 2, frames: [%{mode: :body} | _]} = state, name, _)
       when name in ["password", "passwordhash", "protectionhash"],
       do: state |> put(:layout, name <> "_present", true) |> change_frame(:mode, :skip)

  defp destination(%{frames: [%{mode: :picture_wrapper} | _]} = state, "pict", _),
    do: body_group(state, "pict")

  defp destination(%{frames: [%{mode: :body} | _]} = state, name, _) when name in @body_groups,
    do: body_group(state, name)

  defp destination(%{frames: [%{mode: {:table, table}} | _]} = state, name, _)
       when table in ["listtable", "listoverridetable"] and
              name in ["list", "listlevel", "listoverride", "lfolevel"],
       do: bump(state, :table_counts, name)

  defp destination(%{frames: [%{mode: {:table, "fonttbl"}} | _]} = state, "f", _), do: state

  defp destination(%{frames: [%{mode: {:table, "stylesheet"}} | _]} = state, name, _)
       when name in ["s", "cs", "ds", "ts"], do: state

  defp destination(%{frames: [%{star: true} | _]} = state, _, _),
    do: change_frame(state, :mode, :skip)

  defp destination(state, name, _) when name in @ignored or name in @root_tables,
    do: change_frame(state, :mode, :skip)

  defp destination(%{frames: [%{mode: {:table, table}} | _]} = state, name, _)
       when table in ["info", "userprops", "revtbl"] do
    if name in @info_numbers or name == "proptype",
      do: state,
      else: change_frame(state, :mode, :skip)
  end

  defp destination(state, _, _), do: state

  defp capture(state, kind, key) do
    cap = %{kind: kind, key: key, depth: state.depth, runs: [], size: 0, attrs: %{}}
    %{change_frame(state, :mode, :capture) | capture: cap}
  end

  defp body_group(state, name) when name in ["shppict", "nonshppict"],
    do: state |> bump(:counts, name) |> change_frame(:mode, :picture_wrapper)

  defp body_group(state, name) do
    state = bump(state, :counts, name)

    if name in @details do
      value = %{kind: name, depth: state.depth, attributes: %{}}
      %{change_frame(state, :mode, :detail) | detail: value, detail_count: state.detail_count + 1}
    else
      change_frame(state, :mode, :skip)
    end
  end

  defp word(state, "uc", n) when n in 0..255, do: change_frame(state, :uc, n)

  defp word(state, "uc", _), do: warn(state, :invalid_rtf_unicode_fallback)

  defp word(state, "u", n) when n in -32_768..65_535 do
    state = add_unicode(state, Bitwise.band(n, 65_535))
    %{state | skip: hd(state.frames).uc}
  end

  defp word(state, "u", _), do: warn(state, :invalid_rtf_unicode)

  defp word(state, "ansicpg", n) when n in 1..65_535 do
    state = change_frame(state, :codepage, n)

    if state.depth == 1,
      do: state |> put(:header, "ansicpg", n) |> put(:header, "codepage", n),
      else: state
  end

  defp word(state, "cpg", n) when n in 1..65_535 do
    state = change_frame(state, :codepage, n)
    table_word(state, mode(state), "cpg", n)
  end

  defp word(%{depth: 1} = state, name, n) when name in @header, do: header_word(state, name, n)
  defp word(state, name, n), do: table_word(state, mode(state), name, n)

  defp header_word(state, name, n) do
    cp = %{"ansi" => 1252, "mac" => 10_000, "pc" => 437, "pca" => 850}[name]

    state =
      if cp, do: state |> change_frame(:codepage, cp) |> put(:header, "codepage", cp), else: state

    put(state, :header, name, value(n))
  end

  defp table_word(state, :body, name, n), do: body_word(state, name, n)

  defp table_word(%{depth: depth} = state, {:table, "info"}, name, n)
       when depth in 2..3 and name in @info_numbers and is_integer(n),
       do: put(state, :statistics, name, n)

  defp table_word(%{depth: depth} = state, {:table, "userprops"}, "proptype", n)
       when depth in 2..3,
       do: put(state, :user, :type, n)

  defp table_word(
         %{capture: %{kind: :info, key: key, depth: depth} = cap, depth: depth} = state,
         :capture,
         name,
         n
       )
       when key in @date_fields and name in ["yr", "mo", "dy", "hr", "min", "sec"] and
              is_integer(n),
       do: %{state | capture: %{cap | attrs: Map.put(cap.attrs, name, n)}}

  defp table_word(state, {:table, "fonttbl"}, "f", n) when is_integer(n),
    do: start_definition(state, :font, "f", n)

  defp table_word(state, {:table, "stylesheet"}, name, n)
       when name in ["s", "cs", "ds", "ts"] and is_integer(n),
       do: start_definition(state, :style, name, n)

  defp table_word(state, {:table, "fonttbl"}, "fcharset", n) when is_integer(n) do
    # Font-table names may use the declared character set instead of the document codepage.
    state = definition_attr(state, :font, "fcharset", n)
    cp = font_codepage(n, state.header["codepage"])
    change_frame(state, :codepage, cp)
  end

  defp table_word(state, {:table, "fonttbl"}, name, n) when name in @font_attrs,
    do: definition_attr(state, :font, name, n)

  defp table_word(state, {:table, "stylesheet"}, name, n) when name in @style_attrs,
    do: definition_attr(state, :style, name, n)

  defp table_word(state, {:table, "colortbl"}, name, n)
       when name in ["red", "green", "blue"] and n in 0..255,
       do: put(state, :color, name, n)

  defp table_word(
         %{detail: %{kind: kind, depth: depth} = detail, depth: depth} = state,
         :detail,
         name,
         n
       )
       when (kind == "pict" and name in @picture_attrs) or
              (kind == "object" and name in @object_attrs),
       do: %{state | detail: %{detail | attributes: Map.put(detail.attributes, name, value(n))}}

  defp table_word(state, :capture, name, _), do: special_text(state, name)
  defp table_word(state, _, _, _), do: state

  defp body_word(%{depth: 1} = state, name, _)
       when name in ["password", "passwordhash", "protectionhash"],
       do: put(state, :layout, name <> "_present", true)

  defp body_word(%{depth: 1} = state, name, n) when name in @layout,
    do: put(state, :layout, name, value(n))

  defp body_word(%{depth: 1} = state, "sectd", _), do: %{state | section: %{}}

  defp body_word(%{depth: 1} = state, name, n) when name in @section,
    do: put(state, :section, name, value(n))

  defp body_word(state, "sect", _), do: state |> bump(:counts, "sect") |> flush_section()
  defp body_word(state, name, _) when name in @body_counts, do: bump(state, :counts, name)
  defp body_word(state, _, _), do: state

  defp special_text(state, name) do
    code =
      %{
        "emdash" => 0x2014,
        "endash" => 0x2013,
        "lquote" => 0x2018,
        "rquote" => 0x2019,
        "ldblquote" => 0x201C,
        "rdblquote" => 0x201D,
        "bullet" => 0x2022,
        "tab" => 9,
        "line" => 10,
        "par" => 10
      }[name]

    if code, do: add_unicode(state, code), else: state
  end

  defp text(state, <<>>), do: state

  defp text(state, data) do
    case mode(state) do
      :capture -> append(state, :capture, {hd(state.frames).codepage, data}, byte_size(data))
      {:table, "fonttbl"} -> definition_text(state, :font, data)
      {:table, "stylesheet"} -> definition_text(state, :style, data)
      {:table, "colortbl"} -> colors(state, data)
      {:table, "revtbl"} -> revision_authors(state, data)
      _ -> state
    end
  end

  defp add_unicode(state, code) do
    case mode(state) do
      :capture -> append(state, :capture, {:unicode, code}, 2)
      {:table, "fonttbl"} -> append(state, :font, {:unicode, code}, 2)
      {:table, "stylesheet"} -> append(state, :style, {:unicode, code}, 2)
      _ -> state
    end
  end

  defp append(state, key, run, n) do
    case state[key] do
      %{size: size} = entry when size + n <= @max_text and state.text_bytes + n <= @text_budget ->
        # Copy only selected retained metadata bytes.
        state = check_codepage(state, run)
        run = copy_run(run)

        %{
          Map.put(state, key, %{entry | runs: [run | entry.runs], size: size + n})
          | text_bytes: state.text_bytes + n
        }

      %{} ->
        warn(state, :rtf_metadata_text_limit)

      _ ->
        state
    end
  end

  defp check_codepage(state, {cp, data}) when is_binary(data) do
    if not RTFText.supported?(cp) and Enum.any?(:binary.bin_to_list(data), &(&1 >= 128)),
      do: warn(state, :unsupported_rtf_codepage),
      else: state
  end

  defp check_codepage(state, _), do: state

  defp copy_run({cp, data}) when is_binary(data), do: {cp, :binary.copy(data)}
  defp copy_run(run), do: run

  defp start_definition(state, key, name, n) do
    state = flush_definition(state, key)
    Map.put(state, key, %{depth: state.depth, runs: [], size: 0, attrs: %{name => n}})
  end

  defp definition_attr(state, key, name, n) do
    case state[key] do
      nil -> state
      entry -> Map.put(state, key, %{entry | attrs: Map.put(entry.attrs, name, value(n))})
    end
  end

  defp definition_text(state, key, data) do
    case :binary.match(data, ";") do
      {i, _} ->
        name = binary_part(data, 0, i)
        state |> append(key, {hd(state.frames).codepage, name}, i) |> flush_definition(key)

      :nomatch ->
        append(state, key, {hd(state.frames).codepage, data}, byte_size(data))
    end
  end

  defp colors(state, data) do
    case :binary.match(data, ";") do
      {_, _}
      when is_map_key(state.table_counts, "colors") and
             :erlang.map_get("colors", state.table_counts) >= 8192 ->
        warn(state, :rtf_color_limit)

      {i, _} ->
        state = retain(state, :colors, state.color)
        colors(%{state | color: %{}}, binary_part(data, i + 1, byte_size(data) - i - 1))

      :nomatch ->
        state
    end
  end

  defp revision_authors(state, data) do
    case :binary.match(data, ";") do
      {_, _}
      when is_map_key(state.table_counts, "revision_authors") and
             :erlang.map_get("revision_authors", state.table_counts) >= 8192 ->
        warn(state, :rtf_revision_author_limit)

      {i, _} ->
        revision_authors(
          bump(state, :table_counts, "revision_authors"),
          binary_part(data, i + 1, byte_size(data) - i - 1)
        )

      :nomatch ->
        state
    end
  end

  defp font_codepage(n, default) do
    %{
      2 => 42,
      77 => 10_000,
      128 => 932,
      129 => 949,
      130 => 1361,
      134 => 936,
      136 => 950,
      161 => 1253,
      162 => 1254,
      163 => 1258,
      177 => 1255,
      178 => 1256,
      186 => 1257,
      204 => 1251,
      222 => 874,
      238 => 1250,
      254 => 437,
      255 => 850
    }[n] || default
  end

  defp close_group(state) do
    state
    |> close_capture()
    |> close_definition(:font)
    |> close_definition(:style)
    |> close_detail()
    |> close_user()
  end

  defp close_capture(%{capture: %{depth: d} = cap, depth: d} = state) do
    state = %{state | capture: nil}
    save_capture(state, cap)
  end

  defp close_capture(state), do: state

  defp save_capture(state, %{kind: :info, key: key, attrs: attrs}) when key in @date_fields,
    do: put(state, :dates, key, date(attrs))

  defp save_capture(state, %{kind: :info, key: key, runs: runs}),
    do: put(state, :properties, key, RTFText.decode(runs))

  defp save_capture(state, %{kind: :user, key: "propname", runs: runs}),
    do: put(state, :user, :name, RTFText.decode(runs))

  defp save_capture(state, %{kind: :user, key: "staticval", runs: runs}),
    do: put(state, :user, :raw, RTFText.decode(runs))

  defp date(fields) do
    with {:ok, day} <- Date.new(fields["yr"] || 0, fields["mo"] || 0, fields["dy"] || 0),
         {:ok, time} <- Time.new(fields["hr"] || 0, fields["min"] || 0, fields["sec"] || 0) do
      %{fields: fields, local: NaiveDateTime.new!(day, time)}
    else
      _ -> %{fields: fields, local: nil}
    end
  end

  defp close_definition(state, key) do
    case state[key] do
      %{depth: d} when d == state.depth -> flush_definition(state, key)
      _ -> state
    end
  end

  defp flush_definition(state, key) do
    case state[key] do
      %{attrs: attrs, runs: runs} ->
        target = if key == :font, do: :fonts, else: :styles
        retain(Map.put(state, key, nil), target, %{attributes: attrs, name: RTFText.decode(runs)})

      _ ->
        state
    end
  end

  defp close_detail(%{detail: %{depth: d} = detail, depth: d} = state),
    do: retain(%{state | detail: nil}, :details, Map.delete(detail, :depth))

  defp close_detail(state), do: state

  defp close_user(%{depth: d} = state) when d in 2..3 do
    if mode(state) == {:table, "userprops"}, do: flush_user(state), else: state
  end

  defp close_user(state), do: state

  defp flush_user(%{user: %{name: name, raw: raw, type: type}} = state) do
    prop = %{name: name, type: type, value: typed(type, raw), linked: state.user[:linked] == true}
    retain(%{state | user: %{}, custom_count: state.custom_count + 1}, :custom, prop)
  end

  defp flush_user(state), do: %{state | user: %{}}

  defp typed(30, raw), do: raw
  defp typed(3, raw), do: parse_number(raw, &Integer.parse/1)
  defp typed(5, raw), do: parse_number(raw, &Float.parse/1)
  defp typed(11, raw) when raw in ["1", "-1", "true"], do: true
  defp typed(11, raw) when raw in ["0", "false"], do: false

  defp typed(64, raw) when byte_size(raw) <= 64 do
    with {:error, _} <- DateTime.from_iso8601(raw),
         {:error, _} <- NaiveDateTime.from_iso8601(raw),
         {:error, _} <- Date.from_iso8601(raw) do
      nil
    else
      {:ok, date, _} -> date
      {:ok, date} -> date
    end
  end

  defp typed(_, _), do: nil

  defp parse_number(raw, fun) when byte_size(raw) <= 64 do
    case fun.(raw) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp parse_number(_, _), do: nil

  defp flush_section(state) do
    n = state.section_count + 1
    retain(%{state | section_count: n}, :sections, %{index: n, attributes: state.section})
  end

  defp retain(state, target, descriptor) do
    count_key = Atom.to_string(target)
    state = bump(state, :table_counts, count_key)

    if state.table_counts[count_key] <= @max_descriptors,
      do: Map.update!(state, target, &[descriptor | &1]),
      else: warn(state, :rtf_descriptor_limit)
  end

  defp put(state, key, name, val), do: Map.update!(state, key, &Map.put(&1, name, val))

  defp bump(state, key, name),
    do: Map.update!(state, key, &Map.update(&1, name, 1, fn n -> n + 1 end))

  defp warn(state, warning), do: %{state | warnings: MapSet.put(state.warnings, warning)}
  defp value(nil), do: true
  defp value(n), do: n

  defp geometry(layout) do
    for name <- ~w(paperw paperh margl margr margt margb gutter),
        n = layout[name],
        is_integer(n),
        into: %{} do
      {name, %{twips: n, points: n / 20}}
    end
  end

  defp finish(state, error) do
    warnings = if error, do: MapSet.put(state.warnings, error), else: state.warnings

    %Document{
      format: :rtf,
      intrinsics: %{
        version: state.version,
        header: state.header,
        properties: state.properties,
        dates: state.dates,
        statistics: state.statistics,
        custom_properties: Enum.reverse(state.custom),
        custom_property_count: state.custom_count,
        layout: state.layout,
        page_geometry: geometry(state.layout),
        security:
          Map.take(
            state.layout,
            ~w(formprot revprot annotprot readprot readonlyrecommended password_present passwordhash_present protectionhash_present revtrack revisions)
          ),
        section_count: state.section_count,
        sections: Enum.reverse(state.sections),
        structure: state.counts,
        table_counts: state.table_counts,
        fonts: Enum.reverse(state.fonts),
        styles: Enum.reverse(state.styles),
        colors: Enum.reverse(state.colors),
        picture_object_count: state.detail_count,
        pictures_and_objects: Enum.reverse(state.details),
        binary_bytes: state.binary_bytes,
        complete: MapSet.size(warnings) == 0 and state.closed,
        warnings: Enum.sort(warnings)
      }
    }
  end
end
