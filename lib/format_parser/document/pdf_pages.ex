defmodule FormatParser.Document.PDFPages do
  @moduledoc """
  Bounded PDF page tree traversal; inherits media/crop boxes and rotation.
  Page content and resources are not resolved. Annotation types and file
  specification references are retained without annotation text or actions.
  """
  alias FormatParser.Document.{PDFObjects, PDFText}
  @visit_limit 8192
  @page_limit 4096
  @annotation_limit 128

  @doc "Traverses a Pages tree, preserving declared and observed counts and geometry."
  @spec read(term(), map()) :: {map(), map()}
  def read(root, state) do
    {dictionary, state} = PDFObjects.resolve(root, state)
    declared = if is_map(dictionary), do: count(dictionary["Count"])

    traversal = %{
      pages: [],
      seen: MapSet.new(),
      visited: 0,
      count: 0,
      complete: true,
      attachments: [],
      attachment_refs_complete: true
    }

    {walk, state} = walk(root, %{}, traversal, state, 0)
    pages = Enum.reverse(walk.pages)
    complete = walk.complete and (is_integer(declared) and declared == walk.count)

    {%{
       declared_count: declared,
       observed_count: walk.count,
       pages: pages,
       complete: complete,
       traversal_complete: walk.complete,
       attachment_refs: Enum.reverse(walk.attachments),
       attachment_refs_complete: walk.attachment_refs_complete
     }, state}
  end

  defp walk(_, _, %{visited: @visit_limit} = acc, state, _),
    do: incomplete(acc, state, :page_tree_limit)

  defp walk(_, _, %{count: @page_limit} = acc, state, _),
    do: incomplete(acc, state, :page_count_limit)

  defp walk(_, _, acc, state, depth) when depth >= 32,
    do: incomplete(acc, state, :page_tree_depth)

  defp walk(ref, parent, acc, state, depth) do
    if match?({:ref, _, _}, ref) and MapSet.member?(acc.seen, ref) do
      incomplete(acc, state, :page_tree_cycle)
    else
      {dict, state} = PDFObjects.resolve(ref, state)

      acc = %{
        acc
        | visited: acc.visited + 1,
          seen: if(match?({:ref, _, _}, ref), do: MapSet.put(acc.seen, ref), else: acc.seen)
      }

      node(dict, parent, acc, state, depth)
    end
  end

  defp node(%{"Type" => {:name, "Pages"}} = dict, parent, acc, state, depth) do
    inherited = inherit(parent, dict)

    case PDFObjects.resolve(dict["Kids"], state) do
      {kids, state} when is_list(kids) ->
        walk_kids(kids, inherited, acc, state, depth)

      {_, state} ->
        incomplete(acc, state, :missing_page_kids)
    end
  end

  defp node(%{"Type" => {:name, "Page"}} = dict, parent, acc, state, _) do
    {page, attachments, state} = page(dict, inherit(parent, dict), state, acc.count + 1)

    space = max(512 - length(acc.attachments), 0)

    {%{
       acc
       | count: acc.count + 1,
         pages: [page | acc.pages],
         attachments: Enum.reverse(Enum.take(attachments, space), acc.attachments),
         attachment_refs_complete: acc.attachment_refs_complete and length(attachments) <= space
     }, state}
  end

  defp node(_, _, acc, state, _), do: incomplete(acc, state, :invalid_page_node)

  defp walk_kids(kids, inherited, acc, state, depth) do
    Enum.reduce_while(kids, {acc, state}, fn child, {walk, s} ->
      if walk.visited >= @visit_limit or walk.count >= @page_limit do
        {:halt, incomplete(walk, s, :page_tree_limit)}
      else
        {:cont, walk(child, inherited, walk, s, depth + 1)}
      end
    end)
  end

  defp inherit(parent, dict),
    do: Map.merge(parent, Map.take(dict, ["MediaBox", "CropBox", "Rotate"]))

  defp page(dict, inherited, state, number) do
    {geometry, state} = page_geometry(dict, inherited, state)
    {annotations, state} = PDFObjects.resolve(dict["Annots"], state)
    {summary, annotation_files, state} = annotations(annotations, state)
    {associated, state} = PDFObjects.resolve(dict["AF"], state)
    associated = if is_list(associated), do: Enum.take(associated, 128), else: []

    page =
      Map.merge(geometry, %{
        number: number,
        annotations: summary,
        has_metadata: Map.has_key?(dict, "Metadata"),
        has_transition: Map.has_key?(dict, "Trans")
      })

    {page, associated ++ annotation_files, state}
  end

  defp page_geometry(dict, inherited, state) do
    {media, state} = box(inherited["MediaBox"], state)
    {crop, state} = box(inherited["CropBox"], state)
    {bleed, state} = box(dict["BleedBox"], state)
    {trim, state} = box(dict["TrimBox"], state)
    {art, state} = box(dict["ArtBox"], state)
    {rotate, state} = PDFObjects.resolve(inherited["Rotate"], state)
    {unit, state} = PDFObjects.resolve(dict["UserUnit"], state)
    crop = crop || media
    unit = valid_unit(unit)
    rotation = valid_rotation(rotate)

    geometry = %{
      media_box: media,
      crop_box: crop,
      bleed_box: bleed || crop,
      trim_box: trim || crop,
      art_box: art || crop,
      rotation_degrees: rotation,
      user_unit: unit
    }

    {Map.merge(geometry, dimensions(crop, unit, rotation)), state}
  end

  defp valid_unit(unit) when is_number(unit) and unit > 0 and unit <= 75_000, do: unit
  defp valid_unit(_), do: 1

  defp valid_rotation(rotate) when is_integer(rotate) and rem(rotate, 90) == 0,
    do: Integer.mod(rotate, 360)

  defp valid_rotation(_), do: 0

  defp box(value, state) do
    case PDFObjects.resolve(value, state) do
      {values, state} when is_list(values) and length(values) == 4 ->
        {numbers, state} = Enum.map_reduce(values, state, &PDFObjects.resolve/2)
        if Enum.all?(numbers, &is_number/1), do: {numbers, state}, else: {nil, state}

      {_, state} ->
        {nil, state}
    end
  end

  defp dimensions([x1, y1, x2, y2], unit, rotation) do
    w = abs(x2 - x1) * unit
    h = abs(y2 - y1) * unit

    if rotation in [90, 270],
      do: %{width_points: h, height_points: w},
      else: %{width_points: w, height_points: h}
  end

  defp dimensions(_, _, _), do: %{width_points: nil, height_points: nil}

  defp annotations(list, state) when is_list(list) do
    {records, state} =
      list |> Enum.take(@annotation_limit) |> Enum.map_reduce(state, &annotation/2)

    counts = records |> Enum.map(& &1.subtype) |> Enum.frequencies()
    files = records |> Enum.map(& &1[:file]) |> Enum.reject(&is_nil/1)

    {%{count: length(list), types: counts, complete: length(list) <= @annotation_limit}, files,
     state}
  end

  defp annotations(_, state), do: {%{count: 0, types: %{}, complete: true}, [], state}

  defp annotation(value, state) do
    {dict, state} = PDFObjects.resolve(value, state)
    dict = if is_map(dict), do: dict, else: %{}
    type = PDFText.name(dict["Subtype"]) || "Unknown"
    {%{subtype: type, file: if(type == "FileAttachment", do: dict["FS"])}, state}
  end

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_), do: nil

  defp incomplete(acc, state, warning),
    do: {%{acc | complete: false}, PDFObjects.warn(state, warning)}
end
