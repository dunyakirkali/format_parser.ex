defmodule FormatParser.Document.PDFExtras do
  @moduledoc """
  PDF form, signature, outline and embedded-file descriptors. Does not read
  field values, signature contents/certificates, attachment payloads or actions.
  """
  alias FormatParser.Document.{PDFObjects, PDFText}
  @limit 512

  @doc "Reads bounded AcroForm field and signature document descriptors."
  @spec forms(term(), map()) :: {map() | nil, map()}
  def forms(ref, state) do
    case PDFObjects.resolve(ref, state) do
      {dict, state} when is_map(dict) ->
        {fields, state} = PDFObjects.resolve(dict["Fields"], state)
        acc = %{fields: [], signatures: [], seen: MapSet.new(), visited: 0, complete: true}
        {acc, state} = field_list(fields, nil, acc, state, 0)

        {%{
           field_count: length(acc.fields),
           fields: Enum.reverse(acc.fields),
           signatures: Enum.reverse(acc.signatures),
           signature_flags: dict["SigFlags"],
           needs_appearances: dict["NeedAppearances"],
           has_xfa: Map.has_key?(dict, "XFA"),
           complete: acc.complete
         }, state}

      {_, state} ->
        {nil, state}
    end
  end

  defp field_list(nil, _, acc, state, _), do: {acc, state}

  defp field_list(list, type, acc, state, depth) when is_list(list) do
    Enum.reduce_while(list, {acc, state}, fn ref, {walk, s} ->
      if walk.visited >= @limit,
        do: {:halt, field_incomplete(walk, s, :form_field_limit)},
        else: {:cont, field(ref, type, walk, s, depth)}
    end)
  end

  defp field_list(_, _, acc, state, _), do: field_incomplete(acc, state, :invalid_form_fields)

  defp field(_, _, acc, state, depth) when depth >= 32,
    do: field_incomplete(acc, state, :form_field_depth)

  defp field(ref, previous, acc, state, depth) do
    if match?({:ref, _, _}, ref) and MapSet.member?(acc.seen, ref) do
      field_incomplete(acc, state, :form_field_cycle)
    else
      {dict, state} = PDFObjects.resolve(ref, state)

      acc = %{
        acc
        | visited: acc.visited + 1,
          seen: if(match?({:ref, _, _}, ref), do: MapSet.put(acc.seen, ref), else: acc.seen)
      }

      field_node(dict, previous, acc, state, depth)
    end
  end

  defp field_node(dict, previous, acc, state, depth) when is_map(dict) do
    type = PDFText.name(dict["FT"]) || previous
    {kids, state} = PDFObjects.resolve(dict["Kids"], state)
    {acc, state} = field_descriptor(dict, type, kids, acc, state)
    field_list(kids, type, acc, state, depth + 1)
  end

  defp field_node(_, _, acc, state, _), do: field_incomplete(acc, state, :invalid_form_field)

  # A separate widget with no field name/type is not an additional logical field.
  defp field_descriptor(%{"Subtype" => {:name, "Widget"}} = dict, _type, _, acc, state)
       when not is_map_key(dict, "FT") and not is_map_key(dict, "T"), do: {acc, state}

  defp field_descriptor(dict, type, kids, acc, state) do
    entry = %{
      type: type,
      name: if(not state.encrypted, do: PDFText.text(dict["T"])),
      flags: integer(dict["Ff"]),
      child_count: if(is_list(kids), do: length(kids), else: 0),
      widget: dict["Subtype"] == {:name, "Widget"},
      has_value: Map.has_key?(dict, "V")
    }

    {signature, state} =
      if type == "Sig" and Map.has_key?(dict, "V"),
        do: signature(dict["V"], state),
        else: {nil, state}

    acc = %{
      acc
      | fields: [entry | acc.fields],
        signatures: if(signature, do: [signature | acc.signatures], else: acc.signatures)
    }

    {acc, state}
  end

  defp field_incomplete(acc, state, warning),
    do: {%{acc | complete: false}, PDFObjects.warn(state, warning)}

  @doc "Reads signature dictionary metadata only; does not validate trust or inspect signature bytes."
  @spec signature(term(), map()) :: {map() | nil, map()}
  def signature(ref, state) do
    case PDFObjects.resolve(ref, state) do
      {dict, state} when is_map(dict) ->
        {range, state} = PDFObjects.resolve(dict["ByteRange"], state)

        ranges =
          if is_list(range) and length(range) <= 64 and
               Enum.all?(range, &(is_integer(&1) and &1 >= 0)),
             do: range

        {%{
           type: PDFText.name(dict["Type"]),
           filter: PDFText.name(dict["Filter"]),
           subfilter: PDFText.name(dict["SubFilter"]),
           byte_range: ranges,
           signing_date: if(not state.encrypted, do: PDFText.date(dict["M"])),
           contents_present: Map.has_key?(dict, "Contents"),
           validation: :not_performed
         }, state}

      {_, state} ->
        {nil, state}
    end
  end

  @doc "Reads bounded associated and embedded-file descriptors from catalog and page references."
  @spec attachments(map(), list(), map()) :: {map(), map()}
  def attachments(catalog, page_refs, state) do
    {names, state} = PDFObjects.resolve(catalog["Names"], state)
    names = if is_map(names), do: names, else: %{}
    {tree, state} = name_tree(names["EmbeddedFiles"], state)
    {associated, state} = PDFObjects.resolve(catalog["AF"], state)

    associated =
      if is_list(associated), do: Enum.map(Enum.take(associated, @limit), &{nil, &1}), else: []

    candidates = tree.entries ++ associated ++ Enum.map(Enum.take(page_refs, @limit), &{nil, &1})
    candidates = Enum.uniq_by(candidates, fn {_, ref} -> ref end)
    {files, state} = candidates |> Enum.take(@limit) |> Enum.map_reduce(state, &file_spec/2)

    {%{
       declared_count: length(candidates),
       files: Enum.reject(files, &is_nil/1),
       complete: tree.complete and length(candidates) <= @limit
     }, state}
  end

  defp name_tree(ref, state) do
    acc = %{entries: [], seen: MapSet.new(), visited: 0, complete: true}
    {acc, state} = name_node(ref, acc, state, 0)
    {%{entries: Enum.reverse(acc.entries), complete: acc.complete}, state}
  end

  defp name_node(nil, acc, state, _), do: {acc, state}

  defp name_node(_, acc, state, depth) when depth >= 16,
    do: name_incomplete(acc, state, :name_tree_depth)

  defp name_node(_, %{visited: @limit} = acc, state, _),
    do: name_incomplete(acc, state, :name_tree_limit)

  defp name_node(ref, acc, state, depth) do
    if match?({:ref, _, _}, ref) and MapSet.member?(acc.seen, ref) do
      name_incomplete(acc, state, :name_tree_cycle)
    else
      {dict, state} = PDFObjects.resolve(ref, state)

      acc = %{
        acc
        | visited: acc.visited + 1,
          seen: if(match?({:ref, _, _}, ref), do: MapSet.put(acc.seen, ref), else: acc.seen)
      }

      name_dict(dict, acc, state, depth)
    end
  end

  defp name_dict(dict, acc, state, depth) when is_map(dict) do
    {names, state} = PDFObjects.resolve(dict["Names"], state)
    {kids, state} = PDFObjects.resolve(dict["Kids"], state)
    acc = add_names(names, acc)

    name_kids(kids, acc, state, depth)
  end

  defp name_dict(_, acc, state, _), do: name_incomplete(acc, state, :invalid_name_tree)

  defp name_kids(kids, acc, state, depth) when is_list(kids) do
    Enum.reduce_while(kids, {acc, state}, fn child, {walk, s} ->
      if walk.visited >= @limit or length(walk.entries) >= @limit,
        do: {:halt, name_incomplete(walk, s, :name_tree_limit)},
        else: {:cont, name_node(child, walk, s, depth + 1)}
    end)
  end

  defp name_kids(_, acc, state, _), do: {acc, state}

  defp add_names(nil, acc), do: acc

  defp add_names(list, acc) when is_list(list) do
    pairs =
      list
      |> Enum.chunk_every(2)
      |> Enum.flat_map(fn
        [key, ref] -> [{key, ref}]
        _ -> []
      end)

    space = max(@limit - length(acc.entries), 0)

    %{
      acc
      | entries: Enum.reverse(Enum.take(pairs, space), acc.entries),
        complete: acc.complete and length(pairs) <= space and rem(length(list), 2) == 0
    }
  end

  defp add_names(_, acc), do: %{acc | complete: false}

  defp name_incomplete(acc, state, warning),
    do: {%{acc | complete: false}, PDFObjects.warn(state, warning)}

  defp file_spec({key, ref}, state) do
    {dict, state} = PDFObjects.resolve(ref, state)

    if is_map(dict), do: file_descriptor(key, dict, state), else: {nil, state}
  end

  defp file_descriptor(key, dict, state) do
    {ef, state} = PDFObjects.resolve(dict["EF"], state)
    ef = as_map(ef)
    {object, state} = PDFObjects.object(ef["UF"] || ef["F"], state)
    stream = if object, do: as_map(object.value), else: %{}
    {params, state} = PDFObjects.resolve(stream["Params"], state)
    {length, state} = PDFObjects.resolve(stream["Length"], state)

    value = %{
      filename: if(not state.encrypted, do: filename(key, dict)),
      relationship: PDFText.name(dict["AFRelationship"]),
      mime_type: PDFText.name(stream["Subtype"]),
      embedded: object != nil,
      stream_length: integer(length)
    }

    {Map.merge(value, file_params(as_map(params), state.encrypted)), state}
  end

  defp as_map(value) when is_map(value), do: value
  defp as_map(_), do: %{}

  defp filename(key, dict),
    do: PDFText.text(dict["UF"]) || PDFText.text(dict["F"]) || PDFText.text(key)

  defp file_params(params, encrypted),
    do: %{
      declared_size: integer(params["Size"]),
      creation_date: if(not encrypted, do: PDFText.date(params["CreationDate"])),
      modification_date: if(not encrypted, do: PDFText.date(params["ModDate"]))
    }

  defp integer(n) when is_integer(n), do: n
  defp integer(_), do: nil
end
