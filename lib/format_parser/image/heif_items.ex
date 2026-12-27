defmodule FormatParser.Image.HEIFItems do
  @moduledoc false

  alias FormatParser.Image.HEIFBoxes
  alias FormatParser.Image.HEIFProperties
  alias FormatParser.Metadata.Exif

  @max_items 4096
  @max_extents 32_768
  @max_associations 65_536
  @max_metadata 8 * 1024 * 1024
  @max_item_bytes 2 * 1024 * 1024

  @doc "Reads image item metadata from the file's top-level meta box."
  @spec parse(map() | nil, binary()) :: {map(), [term()]}
  def parse(nil, _), do: {%{}, [:missing_meta_box]}

  def parse(meta, file) do
    {items, item_warnings} = item_info(HEIFBoxes.child(meta, "iinf"))
    {locations, location_warnings} = locations(HEIFBoxes.child(meta, "iloc"))
    {properties, associations, property_warnings} = item_properties(HEIFBoxes.child(meta, "iprp"))
    {references, reference_warnings} = references(HEIFBoxes.child(meta, "iref"))
    primary_id = primary_id(HEIFBoxes.child(meta, "pitm"))

    index = Map.new(locations, &{&1.item_id, &1})

    {payloads, payload_warnings} =
      item_metadata(items, index, file, HEIFBoxes.child(meta, "idat"))

    primary = primary_item(primary_id, items, properties, associations, payloads)

    result = %{
      primary_item_id: primary_id,
      primary_item: primary,
      items: items,
      item_locations: locations,
      item_properties: properties,
      property_associations: associations,
      item_references: references,
      metadata_items: payloads,
      handler: handler(HEIFBoxes.child(meta, "hdlr")),
      data_references: data_references(meta)
    }

    warnings =
      item_warnings ++
        location_warnings ++ property_warnings ++ reference_warnings ++ payload_warnings

    {result, warnings}
  end

  defp data_references(meta) do
    with %{children: _} = dinf <- HEIFBoxes.child(meta, "dinf"),
         %{children: refs} <- HEIFBoxes.child(dinf, "dref") do
      refs |> Enum.take(256) |> Enum.with_index(1) |> Enum.map(&data_reference/1)
    else
      _ -> []
    end
  end

  defp data_reference({%{type: type, data: <<version, flags::24, rest::binary>>}, index})
       when type in ["url ", "urn "] do
    {name, tail} = string(rest)
    {location, _} = string(tail)

    %{
      index: index,
      type: type,
      version: version,
      flags: flags,
      self_contained: Bitwise.band(flags, 1) != 0,
      name: if(type == "urn ", do: name),
      location: if(type == "url ", do: name, else: location)
    }
  end

  defp data_reference({box, index}), do: %{index: index, type: box.type, length: box.data_length}

  defp handler(%{data: <<_::32, _::32, type::binary-size(4), _::96, name::binary>>}) do
    %{type: type, name: name |> :binary.split(<<0>>) |> hd() |> bounded_copy()}
  end

  defp handler(_), do: nil

  defp primary_id(%{data: <<0, _::24, id::16>>}), do: id
  defp primary_id(%{data: <<1, _::24, id::32>>}), do: id
  defp primary_id(_), do: nil

  defp item_info(nil), do: {[], []}

  defp item_info(box) do
    case box.data do
      <<0, _::24, count::16, _::binary>> -> info_entries(box.children, count)
      <<1, _::24, count::32, _::binary>> -> info_entries(box.children, count)
      _ -> {[], [:invalid_iinf]}
    end
  end

  defp info_entries(children, count) do
    entries = Enum.filter(children, &(&1.type == "infe"))
    items = entries |> Enum.take(@max_items) |> Enum.map(&info/1)

    warnings =
      for {true, reason} <- [
            {count != length(entries), :item_count_mismatch},
            {count > @max_items, :item_limit},
            {Enum.any?(items, &is_nil/1), :invalid_item_info}
          ],
          do: reason

    {Enum.reject(items, &is_nil/1), warnings}
  end

  defp info(%{data_length: length}) when length > 65_536, do: nil

  defp info(%{data: data}), do: info_data(data)
  defp info(_), do: nil

  defp info_data(<<2, flags::24, id::16, protection::16, type::binary-size(4), rest::binary>>),
    do: info_fields(id, protection, type, flags, rest)

  defp info_data(<<3, flags::24, id::32, protection::16, type::binary-size(4), rest::binary>>),
    do: info_fields(id, protection, type, flags, rest)

  defp info_data(<<version, flags::24, id::16, protection::16, rest::binary>>)
       when version in [0, 1],
       do: info_fields(id, protection, "mime", flags, rest)

  defp info_data(_), do: nil

  defp info_fields(id, protection, type, flags, rest) do
    {name, tail} = string(rest)

    extra =
      case type do
        "mime" ->
          {content_type, tail} = string(tail)
          {content_encoding, _} = string(tail)
          %{content_type: content_type, content_encoding: content_encoding}

        "uri " ->
          {uri, _} = string(tail)
          %{uri: uri}

        _ ->
          %{}
      end

    Map.merge(
      %{
        item_id: id,
        protection_index: protection,
        item_type: type,
        flags: flags,
        hidden: Bitwise.band(flags, 1) != 0,
        name: name
      },
      extra
    )
  end

  defp string(data) do
    case :binary.split(data, <<0>>) do
      [head, rest] -> {bounded_copy(head), rest}
      [head] -> {bounded_copy(head), <<>>}
    end
  end

  defp bounded_copy(bytes),
    do: bytes |> binary_part(0, min(byte_size(bytes), 4096)) |> :binary.copy()

  defp locations(nil), do: {[], []}

  defp locations(%{
         data:
           <<version, _::24, offset_size::4, length_size::4, base_size::4, index_size::4,
             rest::binary>>
       })
       when version in [0, 1, 2] and offset_size <= 8 and length_size <= 8 and
              base_size <= 8 and index_size <= 8 do
    widths = %{
      offset: offset_size,
      length: length_size,
      base: base_size,
      index: if(version == 0, do: 0, else: index_size)
    }

    id_bytes = if version < 2, do: 2, else: 4

    case integer(rest, id_bytes) do
      {:ok, count, tail} -> location_entries(tail, count, version, widths, @max_extents, [])
      _ -> {[], [:invalid_iloc]}
    end
  end

  defp locations(_), do: {[], [:invalid_iloc]}

  defp location_entries(_, 0, _, _, _, acc), do: {Enum.reverse(acc), []}

  defp location_entries(_, _, _, _, _, acc) when length(acc) >= @max_items,
    do: {Enum.reverse(acc), [:item_location_limit]}

  defp location_entries(data, count, version, widths, budget, acc) do
    case read_location(data, version, widths, budget) do
      {:ok, location, tail, left} ->
        location_entries(tail, count - 1, version, widths, left, [location | acc])

      :error ->
        {Enum.reverse(acc), [:invalid_or_excessive_location]}
    end
  end

  defp read_location(data, version, widths, budget) do
    with {:ok, id, rest} <- integer(data, if(version < 2, do: 2, else: 4)),
         {:ok, method, rest} <- construction(rest, version),
         {:ok, ref, rest} <- integer(rest, 2),
         {:ok, base, rest} <- integer(rest, widths.base),
         {:ok, count, rest} <- integer(rest, 2),
         true <- count <= budget,
         {:ok, extents, tail} <- extents(rest, count, widths, []) do
      {:ok,
       %{
         item_id: id,
         construction_method: method,
         data_reference_index: ref,
         base_offset: base,
         extent_count: count,
         extents: extents
       }, tail, budget - count}
    else
      _ -> :error
    end
  end

  defp construction(data, 0), do: {:ok, 0, data}
  defp construction(<<_::12, method::4, rest::binary>>, _), do: {:ok, method, rest}
  defp construction(_, _), do: :error

  defp extents(data, 0, _, acc), do: {:ok, Enum.reverse(acc), data}

  defp extents(data, count, widths, acc) do
    with {:ok, index, rest} <- integer(data, widths.index),
         {:ok, offset, rest} <- integer(rest, widths.offset),
         {:ok, length, rest} <- integer(rest, widths.length) do
      extent = %{index: index, offset: offset, length: length}
      extents(rest, count - 1, widths, [extent | acc])
    else
      _ -> :error
    end
  end

  defp integer(data, 0), do: {:ok, 0, data}

  defp integer(data, bytes) do
    case data do
      <<value::size(bytes * 8), rest::binary>> -> {:ok, value, rest}
      _ -> :error
    end
  end

  defp item_properties(nil), do: {[], [], []}

  defp item_properties(box) do
    properties =
      case HEIFBoxes.child(box, "ipco") do
        nil -> []
        property_container -> HEIFProperties.parse(property_container.children)
      end

    boxes = HEIFBoxes.children(box, "ipma")

    {associations, warnings, _} =
      Enum.reduce(Enum.take(boxes, 8), {[], [], @max_associations}, fn box,
                                                                       {acc, warnings, budget} ->
        {entries, issues, left} = associations(box, budget)
        {acc ++ entries, warnings ++ issues, left}
      end)

    warnings = if length(boxes) > 8, do: [:association_box_limit | warnings], else: warnings
    warnings = warnings ++ association_warnings(associations, length(properties))
    {properties, associations, warnings}
  end

  defp associations(%{data: <<version, flags::24, count::32, data::binary>>}, budget)
       when version in [0, 1] do
    id_bytes = if version == 0, do: 2, else: 4
    property_bytes = if Bitwise.band(flags, 1) == 1, do: 2, else: 1
    association_entries(data, count, id_bytes, property_bytes, budget, [])
  end

  defp associations(_, budget), do: {[], [:invalid_ipma], budget}

  defp association_entries(_, 0, _, _, budget, acc), do: {Enum.reverse(acc), [], budget}

  defp association_entries(_, _, _, _, budget, acc) when length(acc) >= @max_items,
    do: {Enum.reverse(acc), [:association_item_limit], budget}

  defp association_entries(data, count, id_bytes, property_bytes, budget, acc) do
    with {:ok, id, rest} <- integer(data, id_bytes),
         {:ok, num, rest} <- integer(rest, 1),
         true <- num <= budget,
         {:ok, entries, rest} <- association_values(rest, num, property_bytes) do
      association = %{item_id: id, properties: entries}

      association_entries(rest, count - 1, id_bytes, property_bytes, budget - num, [
        association | acc
      ])
    else
      _ -> {Enum.reverse(acc), [:invalid_or_excessive_association], budget}
    end
  end

  defp association_values(data, count, bytes) do
    size = count * bytes
    bits = bytes * 8 - 1

    case data do
      <<entries::binary-size(size), rest::binary>> ->
        values =
          for <<essential::1, index::size(bits) <- entries>>,
            do: %{essential: essential == 1, property_index: index}

        {:ok, values, rest}

      _ ->
        :error
    end
  end

  defp association_warnings(associations, count) do
    for association <- associations,
        Enum.any?(association.properties, &(&1.property_index > count)),
        do: {:invalid_property_index, association.item_id}
  end

  defp references(nil), do: {[], []}

  defp references(%{data: <<version, _::24, _::binary>>, children: boxes})
       when version in [0, 1] do
    bytes = if version == 0, do: 2, else: 4

    {references, warnings, _} =
      Enum.reduce(boxes, {[], [], @max_associations}, fn box, {acc, warnings, budget} ->
        case reference(box, bytes, budget) do
          {:ok, reference, left} -> {[reference | acc], warnings, left}
          :error -> {acc, [{:invalid_or_excessive_reference, box.offset} | warnings], budget}
        end
      end)

    {Enum.reverse(references), Enum.reverse(warnings)}
  end

  defp references(_), do: {[], [:invalid_iref]}

  defp reference(box, bytes, budget) do
    with {:ok, from, rest} <- integer(box.data, bytes),
         {:ok, count, rest} <- integer(rest, 2),
         true <- count <= budget and byte_size(rest) == count * bytes do
      targets = for <<id::size(bytes * 8) <- rest>>, do: id
      {:ok, %{type: box.type, from_item_id: from, to_item_ids: targets}, budget - count}
    else
      _ -> :error
    end
  end

  defp item_metadata(items, locations, file, idat) do
    selected =
      Enum.filter(items, &(&1.item_type in ["Exif", "mime", "uri ", "grid", "iovl", "tmap"]))

    {payloads, warnings, _} =
      Enum.reduce(selected, {[], [], @max_metadata}, fn item, {acc, warnings, budget} ->
        case item_payload(item, locations[item.item_id], file, idat, budget) do
          {:ok, payload} ->
            {[decode_payload(item, payload) | acc], warnings, budget - byte_size(payload)}

          {:error, reason} ->
            {acc, [{reason, item.item_id} | warnings], budget}
        end
      end)

    {Enum.reverse(payloads), Enum.reverse(warnings)}
  end

  defp item_payload(%{protection_index: protection}, _, _, _, _) when protection != 0,
    do: {:error, :protected_item}

  defp item_payload(_, nil, _, _, _), do: {:error, :missing_item_location}

  defp item_payload(_, %{data_reference_index: ref}, _, _, _) when ref != 0,
    do: {:error, :external_item_reference}

  defp item_payload(_, %{construction_method: 0} = location, file, _, budget),
    do: read_extents(location, file, budget)

  defp item_payload(_, %{construction_method: 1} = location, _, %{data: idat}, budget),
    do: read_extents(location, idat, budget)

  defp item_payload(_, _, _, _, _), do: {:error, :unsupported_item_construction}

  defp read_extents(location, source, budget) do
    size = Enum.reduce(location.extents, 0, &(&1.length + &2))

    valid =
      Enum.all?(location.extents, fn extent ->
        extent.length > 0 and
          location.base_offset + extent.offset + extent.length <= byte_size(source)
      end)

    cond do
      size == 0 or not valid ->
        {:error, :invalid_item_extent}

      size > min(budget, @max_item_bytes) ->
        {:error, :item_metadata_limit}

      true ->
        bytes =
          Enum.map(
            location.extents,
            &binary_part(source, location.base_offset + &1.offset, &1.length)
          )

        {:ok, bytes |> IO.iodata_to_binary() |> :binary.copy()}
    end
  end

  defp decode_payload(item, data) do
    base = %{item_id: item.item_id, item_type: item.item_type, length: byte_size(data), raw: data}
    Map.put(base, :value, payload_value(item, data))
  end

  defp payload_value(%{item_type: "Exif"}, <<offset::32, rest::binary>>)
       when offset < byte_size(rest) do
    tiff = binary_part(rest, offset, byte_size(rest) - offset)
    %{tiff_offset: 4 + offset, exif: Exif.parse(tiff)}
  end

  defp payload_value(%{item_type: "Exif"}, _), do: %{warning: :invalid_exif_offset}

  defp payload_value(%{item_type: "mime", content_type: type, content_encoding: encoding}, data)
       when type in ["application/rdf+xml", "application/xmp+xml"] and encoding in [nil, ""],
       do: %{xmp: data}

  defp payload_value(%{item_type: "grid"}, <<0, flags, rows, cols, rest::binary>>) do
    size = if Bitwise.band(flags, 1) == 1, do: 32, else: 16

    case rest do
      <<width::size(size), height::size(size)>> ->
        %{rows: rows + 1, columns: cols + 1, width_px: width, height_px: height}

      _ ->
        %{warning: :invalid_grid_dimensions}
    end
  end

  defp payload_value(_, _), do: nil

  defp primary_item(nil, _, _, _, _), do: nil

  defp primary_item(id, items, properties, associations, payloads) do
    by_index = List.to_tuple(properties)

    associated =
      associations |> Enum.filter(&(&1.item_id == id)) |> Enum.flat_map(& &1.properties)

    props =
      for a <- associated,
          a.property_index > 0 and a.property_index <= tuple_size(by_index),
          do: Map.put(elem(by_index, a.property_index - 1), :essential, a.essential)

    item = Enum.find(items, &(&1.item_id == id))
    payload = Enum.find(payloads, &(&1.item_id == id))
    %{item_id: id, info: item, properties: props, metadata: if(payload, do: payload.value)}
  end
end
