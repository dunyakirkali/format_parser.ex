defmodule FormatParser.Document.ODFFormula do
  @moduledoc """
  OpenDocument Formula package and root MathML structural metadata.
  Counts recognized elements but never retains or evaluates expressions,
  token text, annotation payloads, or linked content.
  """
  alias FormatParser.Document
  alias FormatParser.Document.{ODFMetadata, ODFPackage, ODFSettings, ODFStyles, OPCZIP}
  @math "http://www.w3.org/1998/Math/MathML"
  @xlink "http://www.w3.org/1999/xlink"
  @presentation ~w(mi mn mo mtext ms mspace mglyph mrow mfrac msqrt mroot mstyle merror mpadded mphantom mfenced menclose msub msup msubsup munder mover munderover mmultiscripts mprescripts none mtable mtr mlabeledtr mtd maligngroup malignmark maction mstack mlongdiv msgroup msrow mscarries mscarry msline)
  @tokens ~w(mi mn mo mtext ms mglyph ci cn csymbol cs cbytes)
  @content ~w(apply bind bvar condition domainofapplication lowlimit uplimit degree logbase interval inverse lambda compose ident domain codomain image piecewise piece otherwise set list vector matrix matrixrow selector ci cn csymbol cs cbytes declare reln fn sep)
  @operators ~w(plus minus times divide quotient rem power root factorial abs conjugate arg real imaginary floor ceiling max min gcd lcm eq neq gt lt geq leq equivalent approx factorof and or xor not implies forall exists in notin subset prsubset notsubset notprsubset setdiff union intersect cartesianproduct card sum product int diff partialdiff limit tendsto grad divergence curl laplacian exp ln log sin cos tan sec csc cot sinh cosh tanh sech csch coth arcsin arccos arctan arcsec arccsc arccot arcsinh arccosh arctanh arcsech arccsch arccoth mean sdev variance median mode moment determinant transpose scalarproduct vectorproduct outerproduct)
  @constants ~w(integers reals rationals naturalnumbers complexes primes exponentiale imaginaryi notanumber true false emptyset pi eulergamma infinity)
  @known @presentation ++
           @content ++ @operators ++ @constants ++ ~w(math semantics annotation annotation-xml)
  @encodings [
    "StarMath 5.0",
    "StarMath",
    "application/mathml+xml",
    "MathML-Content",
    "MathML-Presentation",
    "application/x-tex",
    "LaTeX",
    "TeX",
    "OpenMath"
  ]
  @max_tables 512
  @formula_settings ~w(TopMargin BottomMargin LeftMargin RightMargin BaseLine BaseFontHeight Alignment GreekCharStyle IsTextMode IsRightToLeft IsScaleAllBrackets LoadReadonly SaveThumbnail RelativeSymbolPrimaryHeight RelativeSymbolMinimumHeight RelativeSpacing RelativeScaleBracketExcessSize RelativeRootSpacing RelativeOperatorSpacing RelativeOperatorExcessSize RelativeMatrixLineSpacing RelativeMatrixColumnSpacing RelativeLowerLimitDistance RelativeUpperLimitDistance RelativeIndexSubscript RelativeIndexSuperscript RelativeFractionNumeratorHeight RelativeFractionDenominatorDepth RelativeFractionBarLineWeight RelativeFractionBarExcessLength RelativeFontHeightText RelativeFontHeightOperators RelativeFontHeightIndices RelativeFontHeightFunctions RelativeFontHeightLimits RelativeLineSpacing RelativeBracketDistance RelativeBracketExcessSize FontVariablesIsItalic FontVariablesIsBold FontTextIsItalic FontTextIsBold FontNumbersIsItalic FontNumbersIsBold FontFunctionsIsItalic FontFunctionsIsBold FontMathIsItalic FontMathIsBold FontSerifIsItalic FontSerifIsBold FontSansIsItalic FontSansIsBold FontFixedIsItalic FontFixedIsBold)

  @doc "Reads shared ODF package metadata and the root formula's MathML structure."
  @spec parse(map(), binary()) :: Document.t()
  def parse(zip, mime) do
    {package, zip} = ODFPackage.read(zip, mime)
    {metadata, zip} = ODFMetadata.read(zip)
    {styles, zip} = ODFStyles.read(zip)
    {settings, zip} = ODFSettings.read(zip, @formula_settings)
    {math, zip} = ODFPackage.xml(zip, "content.xml", initial(), &event/2, true)
    zip = validate(zip, math)

    %Document{
      format: :odf,
      intrinsics: %{
        mimetype: mime,
        subtype: :formula,
        version: metadata.version || (package.root && package.root.version) || package.version,
        properties: metadata,
        formula_count: if(math.root, do: 1, else: 0),
        formula: finish(math),
        styles: styles,
        settings: settings,
        package: package,
        security: package.security,
        complete: zip.warnings == [] and math.root,
        warnings: Enum.reverse(zip.warnings)
      }
    }
  end

  defp initial do
    %{
      root: false,
      display: nil,
      element_counts: %{},
      max_depth: 0,
      link_count: 0,
      annotation_count: 0,
      annotation_encodings: %{},
      tables: [],
      table_count: 0,
      active_tables: [],
      invalid_spans: 0
    }
  end

  defp event({:start, [{"math", @math}], attrs}, acc) do
    display = attr(attrs, "display")
    mode = attr(attrs, "mode")

    display =
      cond do
        display in ["block", "inline"] -> display
        mode == "display" -> "block"
        mode == "inline" -> "inline"
        true -> nil
      end

    count(%{acc | root: true, display: display}, "math", 1, attrs)
  end

  defp event({:start, [{name, @math} | parents] = path, attrs}, %{root: true} = acc) do
    if expression_path?(parents) do
      acc
      |> count(name, length(path), attrs)
      |> structure(name, path, attrs)
    else
      acc
    end
  end

  defp event({:end, [{name, @math} | _] = path}, acc)
       when name in ["mtable", "matrix", "piecewise"],
       do: close_table(acc, length(path))

  defp event(_, acc), do: acc

  defp expression_path?(parents) do
    Enum.all?(parents, fn {name, ns} ->
      ns == @math and name != "annotation" and name != "annotation-xml"
    end)
  end

  defp count(acc, name, depth, attrs) do
    key = if name in @known, do: name, else: "unknown"

    %{
      acc
      | element_counts: increment(acc.element_counts, key),
        max_depth: max(acc.max_depth, depth),
        link_count: acc.link_count + link_count(attrs)
    }
  end

  defp link_count(attrs) do
    Enum.count(
      [attr(attrs, "href"), attrs[{"href", @xlink}], attr(attrs, "definitionURL")],
      &is_binary/1
    )
  end

  defp increment(map, key), do: Map.update(map, key, 1, &(&1 + 1))

  defp attr(attrs, name), do: attrs[{name, nil}] || attrs[{name, @math}]

  defp structure(acc, name, _, attrs) when name in ["annotation", "annotation-xml"] do
    value = attr(attrs, "encoding")
    encoding = if value in @encodings, do: value, else: "other_or_unspecified"

    %{
      acc
      | annotation_count: acc.annotation_count + 1,
        annotation_encodings: increment(acc.annotation_encodings, encoding)
    }
  end

  defp structure(acc, name, path, _) when name in ["mtable", "matrix", "piecewise"] do
    acc = table_structure(acc, name, path, %{})
    n = acc.table_count + 1

    table = %{
      index: n,
      kind: name,
      depth: length(path),
      row_count: 0,
      labeled_row_count: 0,
      cell_count: 0,
      maximum_declared_columns: 0,
      current_columns: 0,
      current_cells: 0,
      span_cell_count: 0,
      otherwise_count: 0
    }

    %{acc | table_count: n, active_tables: [table | acc.active_tables]}
  end

  defp structure(acc, name, path, attrs), do: table_structure(acc, name, path, attrs)

  defp table_structure(%{active_tables: [table | tail]} = acc, name, path, attrs) do
    {table, invalid} = table_event(table, name, path, attrs)
    %{acc | active_tables: [table | tail], invalid_spans: acc.invalid_spans + invalid}
  end

  defp table_structure(acc, _, _, _), do: acc

  defp table_event(
         %{depth: depth, kind: "mtable"} = table,
         name,
         [_, {"mtable", @math} | _] = path,
         _
       )
       when name in ["mtr", "mlabeledtr"] and length(path) == depth + 1,
       do: {new_row(table, name == "mlabeledtr"), 0}

  defp table_event(
         %{depth: depth, kind: "matrix"} = table,
         "matrixrow",
         [_, {"matrix", @math} | _] = path,
         _
       )
       when length(path) == depth + 1,
       do: {new_row(table, false), 0}

  defp table_event(
         %{depth: depth, kind: "mtable"} = table,
         "mtd",
         [_, {parent, @math}, {"mtable", @math} | _] = path,
         attrs
       )
       when parent in ["mtr", "mlabeledtr"] and length(path) == depth + 2 do
    {col, ci} = span(attr(attrs, "columnspan"))
    {row, ri} = span(attr(attrs, "rowspan"))
    {cell(table, col, row), ci + ri}
  end

  defp table_event(
         %{depth: depth, kind: "matrix"} = table,
         name,
         [_, {"matrixrow", @math}, {"matrix", @math} | _] = path,
         _
       )
       when length(path) == depth + 2 and name != "matrixrow",
       do: {cell(table, 1, 1), 0}

  defp table_event(
         %{depth: depth, kind: "piecewise"} = table,
         "piece",
         [_, {"piecewise", @math} | _] = path,
         _
       )
       when length(path) == depth + 1,
       do: {new_row(table, false), 0}

  defp table_event(
         %{depth: depth, kind: "piecewise"} = table,
         "otherwise",
         [_, {"piecewise", @math} | _] = path,
         _
       )
       when length(path) == depth + 1,
       do: {%{new_row(table, false) | otherwise_count: table.otherwise_count + 1}, 0}

  defp table_event(
         %{depth: depth, kind: "piecewise"} = table,
         _,
         [_, {parent, @math}, {"piecewise", @math} | _] = path,
         _
       )
       when parent in ["piece", "otherwise"] and length(path) == depth + 2,
       do: {cell(table, 1, 1), 0}

  defp table_event(table, _, _, _), do: {table, 0}

  defp new_row(table, labeled) do
    %{
      table
      | row_count: table.row_count + 1,
        labeled_row_count: table.labeled_row_count + if(labeled, do: 1, else: 0),
        current_columns: 0,
        current_cells: if(labeled, do: -1, else: 0)
    }
  end

  defp cell(%{current_cells: -1} = table, _, _), do: %{table | current_cells: 0}

  defp cell(table, columnspan, rowspan) do
    columns = table.current_columns + columnspan

    %{
      table
      | cell_count: table.cell_count + 1,
        current_cells: table.current_cells + 1,
        current_columns: columns,
        maximum_declared_columns: max(table.maximum_declared_columns, columns),
        span_cell_count: table.span_cell_count + if(columnspan > 1 or rowspan > 1, do: 1, else: 0)
    }
  end

  defp span(nil), do: {1, 0}

  defp span(value) do
    case ODFPackage.integer(value) do
      n when n in 1..1_000_000 -> {n, 0}
      n when is_integer(n) and n > 1_000_000 -> {1_000_000, 1}
      _ -> {1, 1}
    end
  end

  defp close_table(%{active_tables: [%{depth: depth} = table | tail]} = acc, depth) do
    table = Map.drop(table, [:depth, :current_columns, :current_cells])
    tables = if table.index <= @max_tables, do: [table | acc.tables], else: acc.tables
    %{acc | active_tables: tail, tables: tables}
  end

  defp close_table(acc, _), do: acc

  defp validate(zip, math) do
    zip = if math.root, do: zip, else: OPCZIP.warn(zip, :invalid_odf_formula_root)
    zip = if math.table_count > @max_tables, do: OPCZIP.warn(zip, :formula_table_limit), else: zip
    if math.invalid_spans > 0, do: OPCZIP.warn(zip, :invalid_or_clipped_math_spans), else: zip
  end

  defp finish(math) do
    counts = math.element_counts
    presentation = total(counts, @presentation)
    content = total(counts, @content ++ @operators ++ @constants)

    math
    |> Map.drop([:root, :active_tables])
    |> Map.put(:present, math.root)
    |> Map.put(:markup_type, markup_type(presentation, content))
    |> Map.put(:element_count, total(counts, Map.keys(counts)))
    |> Map.put(:token_count, total(counts, @tokens))
    |> Map.put(:operator_count, total(counts, ["mo" | @operators]))
    |> Map.put(:presentation_element_count, presentation)
    |> Map.put(:content_element_count, content)
    |> Map.update!(:tables, &Enum.sort_by(&1, fn table -> table.index end))
  end

  defp total(counts, names), do: Enum.sum(Enum.map(names, &Map.get(counts, &1, 0)))
  defp markup_type(p, c) when p > 0 and c > 0, do: :mixed
  defp markup_type(p, _) when p > 0, do: :presentation
  defp markup_type(_, c) when c > 0, do: :content
  defp markup_type(_, _), do: :unknown
end
