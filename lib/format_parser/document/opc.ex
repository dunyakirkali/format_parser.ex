defmodule FormatParser.Document.OPC do
  @moduledoc """
  Open Packaging Conventions metadata: content types, relationships and
  inert part resolution. Targets are never retrieved from outside the ZIP.
  """
  alias FormatParser.Document.{OPCXML, OPCZIP}
  @rels "http://schemas.openxmlformats.org/package/2006/relationships"
  @types "http://schemas.openxmlformats.org/package/2006/content-types"
  @rel_limit 4096

  @doc "Reads package content-type declarations and relationships."
  @spec package(map()) :: {map(), map()}
  def package(zip) do
    {types, zip} = xml(zip, "[Content_Types].xml", %{defaults: %{}, overrides: %{}}, &content/2)
    {rels, zip} = relationships(zip, nil)
    {%{content_types: types, relationships: rels}, zip}
  end

  @doc "Reads a bounded XML part, optionally preprocessing trusted caller-defined inert declarations."
  @spec xml(map(), binary(), term(), (term(), term() -> term()), (binary() -> binary())) ::
          {term(), map()}
  def xml(zip, path, initial, reducer, preprocess \\ fn binary -> binary end) do
    {data, zip} = OPCZIP.read(zip, path)

    case data do
      nil ->
        {initial, zip}

      binary ->
        {value, complete} = OPCXML.reduce(preprocess.(binary), initial, reducer)
        {value, if(complete, do: zip, else: OPCZIP.warn(zip, {path, :incomplete_xml}))}
    end
  end

  defp content({:start, [{"Default", @types}, {"Types", @types}], attrs}, acc) do
    extension = attrs[{"Extension", nil}]
    type = attrs[{"ContentType", nil}]

    if is_binary(extension) and is_binary(type) and map_size(acc.defaults) < @rel_limit,
      do: put_in(acc, [:defaults, String.downcase(extension)], type),
      else: acc
  end

  defp content({:start, [{"Override", @types}, {"Types", @types}], attrs}, acc) do
    type = attrs[{"ContentType", nil}]

    case attrs[{"PartName", nil}] do
      <<"/", part::binary>> when is_binary(type) and map_size(acc.overrides) < @rel_limit ->
        case OPCZIP.key(part) do
          {:ok, key} -> put_in(acc, [:overrides, key], type)
          _ -> acc
        end

      _ ->
        acc
    end
  end

  defp content(_, acc), do: acc

  @doc "Returns the MIME type declared for a named package part."
  @spec content_type(map(), binary()) :: binary() | nil
  def content_type(types, name) do
    extension = name |> Path.extname() |> String.trim_leading(".") |> String.downcase()
    types.overrides[String.downcase(name)] || types.defaults[extension]
  end

  @doc "Reads the relationship part for the package root or a particular source part."
  @spec relationships(map(), binary() | nil) :: {list(), map()}
  def relationships(zip, source) do
    path = rel_path(source)
    {acc, zip} = xml(zip, path, %{list: [], count: 0}, &relation/2)
    {Enum.map(Enum.reverse(acc.list), &target(&1, source, zip)), zip}
  end

  defp rel_path(nil), do: "_rels/.rels"

  defp rel_path(source) do
    directory = Path.dirname(source)

    Path.join([
      if(directory == ".", do: "", else: directory),
      "_rels",
      Path.basename(source) <> ".rels"
    ])
  end

  defp relation({:start, [{"Relationship", @rels}, {"Relationships", @rels}], attrs}, acc)
       when acc.count < @rel_limit do
    id = attrs[{"Id", nil}]
    type = attrs[{"Type", nil}]
    target = attrs[{"Target", nil}]
    mode = attrs[{"TargetMode", nil}] || "Internal"

    if is_binary(id) and is_binary(type) and is_binary(target) do
      relation = %{id: id, type: type, target: target, mode: mode}
      %{acc | list: [relation | acc.list], count: acc.count + 1}
    else
      acc
    end
  end

  defp relation(_, acc), do: acc

  defp target(%{mode: "Internal"} = rel, source, zip) do
    path = resolve_target(rel.target, source)
    Map.merge(rel, %{part: path, present: is_binary(path) and OPCZIP.entry(zip, path) != nil})
  end

  defp target(rel, _, _), do: Map.merge(rel, %{part: nil, present: false})

  @doc "Resolves an internal URI path within the package root; rejects traversal above root."
  @spec resolve_target(binary(), binary() | nil) :: binary() | nil
  def resolve_target(target, source) when is_binary(target) do
    # URI fragments describe locations in an existing part. Never resolve a
    # scheme, authority, percent-encoded separator, query or backslash.
    path = target |> String.split("#", parts: 2) |> hd()

    cond do
      path == "" -> source
      String.contains?(path, [":", "\\", "?", "%"]) or String.starts_with?(path, "//") -> nil
      true -> normalize(path, source)
    end
  end

  def resolve_target(_, _), do: nil

  defp normalize(path, source) do
    base =
      if String.starts_with?(path, "/") or is_nil(source),
        do: [],
        else: source |> String.split("/") |> Enum.drop(-1) |> Enum.reverse()

    segments = path |> String.trim_leading("/") |> String.split("/")

    case Enum.reduce_while(segments, base, &segment/2) do
      :invalid ->
        nil

      list ->
        result = list |> Enum.reverse() |> Enum.join("/")
        if match?({:ok, _}, OPCZIP.key(result)), do: result
    end
  end

  defp segment(".", acc), do: {:cont, acc}
  defp segment("..", [_ | tail]), do: {:cont, tail}
  defp segment(part, _) when part in ["..", ""], do: {:halt, :invalid}
  defp segment(part, acc), do: {:cont, [part | acc]}

  @doc "Returns the first existing internal relationship part of the specified type."
  @spec related(list(), binary()) :: binary() | nil
  def related(rels, suffix) do
    Enum.find_value(rels, fn r ->
      if r.present and relationship_type?(r.type, suffix), do: r.part
    end)
  end

  @doc "Matches known Transitional, Strict and OPC relationship type namespaces."
  @spec relationship_type?(binary(), binary()) :: boolean()
  def relationship_type?(type, suffix) do
    type in [
      "http://schemas.openxmlformats.org/officeDocument/2006/relationships/" <> suffix,
      "http://purl.oclc.org/ooxml/officeDocument/relationships/" <> suffix,
      @rels <> "/" <> suffix,
      "http://schemas.openxmlformats.org/package/2006/relationships/metadata/" <> suffix
    ]
  end
end
