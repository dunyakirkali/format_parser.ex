defmodule FormatParser.Document.CFB do
  @moduledoc """
  Bounded, read-only Compound File Binary (MS-CFB) reader. Resolves reachable
  directory entries and selected stream ranges without extracting files,
  concatenating unrequested streams, or traversing embedded payloads.
  """
  alias FormatParser.Document.OLEPS
  @signature <<0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1>>
  @free 0xFFFFFFFF
  @eoc 0xFFFFFFFE
  @fatsect 0xFFFFFFFD
  @difsect 0xFFFFFFFC
  @max_table 16 * 1024 * 1024
  @max_chain 65_536
  @max_directory 8192
  @max_range 8 * 1024 * 1024

  @doc "Opens a CFB v3 or v4 container, validating header, allocation and directory topology."
  @spec open(binary()) :: {:ok, map()} | {:error, atom()}
  def open(file) do
    with {:ok, header} <- header(file),
         {:ok, fat, reserved, fat_warnings} <- fat(header),
         state =
           Map.merge(header, %{
             fat: fat,
             reserved: reserved,
             warnings: header.warnings ++ fat_warnings
           }),
         {:ok, state} <- directory(state) do
      mini(state)
    end
  end

  defp header(
         <<@signature, _clsid::binary-16, minor::little-16, major::little-16, 0xFFFE::little-16,
           shift::little-16, 6::little-16, _reserved::binary-6, dir_count::little-32,
           fat_count::little-32, dir_start::little-32, _transaction::little-32, 4096::little-32,
           mini_start::little-32, mini_count::little-32, dif_start::little-32,
           dif_count::little-32, difat::binary-436, _::binary>> = file
       )
       when (major == 3 and shift == 9) or (major == 4 and shift == 12) do
    size = Bitwise.bsl(1, shift)
    count = div(byte_size(file), size) - 1

    state = %{
      file: file,
      version: major,
      minor_version: minor,
      sector_size: size,
      sector_count: count,
      directory_sector_count: dir_count,
      fat_sector_count: fat_count,
      directory_start: dir_start,
      minifat_start: mini_start,
      minifat_sector_count: mini_count,
      difat_start: dif_start,
      difat_sector_count: dif_count,
      initial_difat: difat,
      warnings: if(rem(byte_size(file), size) == 0, do: [], else: [:trailing_partial_cfb_sector])
    }

    if valid_header?(state), do: {:ok, state}, else: {:error, :invalid_cfb_header}
  end

  defp header(_), do: {:error, :invalid_cfb_header}

  defp valid_header?(state) do
    state.sector_count >= 2 and state.fat_sector_count > 0 and
      state.fat_sector_count * state.sector_size <= @max_table and
      state.fat_sector_count <= state.sector_count and
      state.difat_sector_count <= min(state.sector_count, 1024) and
      state.minifat_sector_count * state.sector_size <= @max_table and
      state.minifat_sector_count <= state.sector_count and
      (state.version != 3 or state.directory_sector_count == 0)
  end

  defp fat(state) do
    first = for <<n::little-32 <- state.initial_difat>>, n != @free, do: n

    with {:ok, ids, dif_ids} <-
           difat(
             state,
             state.difat_start,
             state.difat_sector_count,
             Enum.reverse(first),
             %{}
           ),
         true <- length(ids) == state.fat_sector_count,
         true <- length(Enum.uniq(ids)) == length(ids),
         true <- Enum.all?(ids, &regular?(state, &1)),
         true <- disjoint?(ids, dif_ids) do
      fat = ids |> Enum.map(&sector(state, &1)) |> IO.iodata_to_binary()

      validate_fat(state, fat, ids, dif_ids)
    else
      _ -> {:error, :invalid_cfb_difat}
    end
  end

  defp validate_fat(state, fat, ids, dif_ids) do
    if Enum.all?(ids, &(entry(fat, &1) in [@fatsect, @eoc])) and
         Enum.all?(Map.keys(dif_ids), &(entry(fat, &1) == @difsect)) and
         byte_size(fat) >= state.sector_count * 4 do
      warnings =
        if Enum.any?(ids, &(entry(fat, &1) == @eoc)),
          do: [:nonconformant_cfb_fat_marker],
          else: []

      {:ok, fat, reserve(dif_ids, ids), warnings}
    else
      {:error, :invalid_cfb_fat}
    end
  end

  defp difat(_, next, 0, ids, seen) when next in [@eoc, @free],
    do: {:ok, Enum.reverse(ids), seen}

  defp difat(state, next, remaining, ids, seen) when remaining > 0 do
    if regular?(state, next) and not Map.has_key?(seen, next) do
      size = state.sector_size - 4
      <<data::binary-size(size), next_id::little-32>> = sector(state, next)
      added = for <<n::little-32 <- data>>, n != @free, do: n

      if length(added) + length(ids) <= state.fat_sector_count do
        difat(state, next_id, remaining - 1, Enum.reverse(added, ids), Map.put(seen, next, true))
      else
        {:error, :invalid_cfb_difat}
      end
    else
      {:error, :invalid_cfb_difat}
    end
  end

  defp difat(_, _, _, _, _), do: {:error, :invalid_cfb_difat}

  defp directory(state) do
    cap = div(@max_directory * 128, state.sector_size)

    with {:ok, ids} <- chain(state.fat, state.directory_start, state.sector_count, cap),
         true <- state.version == 3 or length(ids) == state.directory_sector_count,
         true <- disjoint?(ids, state.reserved),
         data = sectors(state, ids),
         entries = entries(data, state.version),
         %{kind: :root, left: @free, right: @free} = root <- Map.get(entries, 0),
         {:ok, reachable} <- tree(entries, root.child),
         {:ok, roots} <- root_entries(entries, reachable) do
      {:ok,
       Map.merge(state, %{
         entries: entries,
         root: root,
         reachable: reachable,
         roots: roots,
         reserved: reserve(state.reserved, ids)
       })}
    else
      _ -> {:error, :invalid_cfb_directory}
    end
  end

  defp entries(data, version) do
    data
    |> Stream.unfold(fn
      <<record::binary-128, rest::binary>> -> {record, rest}
      _ -> nil
    end)
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {record, index}, acc ->
      case directory_entry(record, version, index) do
        nil -> acc
        value -> Map.put(acc, index, value)
      end
    end)
  end

  defp directory_entry(
         <<name::binary-64, len::little-16, type, _color, left::little-32, right::little-32,
           child::little-32, clsid::binary-16, flags::little-32, created::little-64,
           modified::little-64, start::little-32, size::little-64>>,
         version,
         index
       )
       when type in [1, 2, 5] and len in 2..64 and rem(len, 2) == 0 do
    with <<actual::binary-size(len - 2), 0, 0, _::binary>> <- name,
         value when is_binary(value) <- :unicode.characters_to_binary(actual, {:utf16, :little}) do
      %{
        index: index,
        kind: %{1 => :storage, 2 => :stream, 5 => :root}[type],
        name: value,
        left: left,
        right: right,
        child: child,
        clsid: Base.encode16(clsid, case: :lower),
        flags: flags,
        created_filetime: created,
        modified_filetime: modified,
        start: start,
        size: if(version == 3, do: Bitwise.band(size, 0xFFFFFFFF), else: size)
      }
    else
      _ -> nil
    end
  end

  defp directory_entry(_, _, _), do: nil

  defp tree(entries, child), do: tree(entries, [{child, 0}], %{}, %{})
  defp tree(_, [], _, acc), do: {:ok, acc}
  defp tree(entries, [{@free, _} | rest], seen, acc), do: tree(entries, rest, seen, acc)

  defp tree(entries, [{id, parent} | rest], seen, acc) do
    case {Map.get(entries, id), Map.has_key?(seen, id)} do
      {%{kind: kind} = item, false} when kind in [:storage, :stream] ->
        if kind == :stream and item.child != @free do
          {:error, :invalid_cfb_tree}
        else
          children = [{item.left, parent}, {item.right, parent}, {item.child, id} | rest]
          tree(entries, children, Map.put(seen, id, true), Map.put(acc, id, parent))
        end

      _ ->
        {:error, :invalid_cfb_tree}
    end
  end

  defp root_entries(entries, reachable) do
    roots = for {id, 0} <- reachable, do: Map.fetch!(entries, id)
    names = Enum.map(roots, &String.downcase(&1.name))

    if length(names) == length(Enum.uniq(names)),
      do: {:ok, Map.new(roots, &{String.downcase(&1.name), &1})},
      else: {:error, :duplicate_cfb_root_name}
  end

  defp mini(state) do
    with {:ok, fat_ids} <-
           exact_chain(
             state.fat,
             state.minifat_start,
             state.sector_count,
             state.minifat_sector_count,
             state.reserved
           ),
         reserved = reserve(state.reserved, fat_ids),
         count = ceil_div(state.root.size, state.sector_size),
         {:ok, root_ids} <-
           exact_chain(state.fat, state.root.start, state.sector_count, count, reserved) do
      {:ok,
       Map.merge(state, %{
         minifat: sectors(state, fat_ids),
         root_chain: List.to_tuple(root_ids),
         reserved: reserve(reserved, root_ids)
       })}
    else
      _ -> {:error, :invalid_cfb_ministream}
    end
  end

  @doc "Returns a validated root directory descriptor, case-insensitively."
  @spec root_entry(map(), binary()) :: map() | nil
  def root_entry(state, name), do: Map.get(state.roots, String.downcase(name))

  @doc "Validates an explicitly selected root stream chain and returns a random-access view."
  @spec stream(map(), binary()) :: {:ok, map()} | {:error, atom()}
  def stream(state, name) do
    case root_entry(state, name) do
      %{kind: :stream, size: size} = item when size < 4096 -> mini_view(state, item)
      %{kind: :stream} = item -> regular_view(state, item)
      _ -> {:error, :missing_cfb_stream}
    end
  end

  defp regular_view(state, item) do
    n = ceil_div(item.size, state.sector_size)

    with {:ok, ids} <- exact_chain(state.fat, item.start, state.sector_count, n, state.reserved) do
      {:ok,
       %{
         state: state,
         item: item,
         chain: List.to_tuple(ids),
         unit: state.sector_size,
         mini: false
       }}
    end
  end

  defp mini_view(state, item) do
    count = div(state.root.size, 64)
    n = ceil_div(item.size, 64)

    with {:ok, ids} <- exact_chain(state.minifat, item.start, count, n, %{}) do
      {:ok, %{state: state, item: item, chain: List.to_tuple(ids), unit: 64, mini: true}}
    end
  end

  defp exact_chain(_, start, _, 0, _) when start in [@eoc, @free], do: {:ok, []}

  defp exact_chain(table, start, limit, n, reserved) when n in 1..@max_chain do
    with {:ok, ids} <- chain(table, start, limit, n),
         true <- length(ids) == n and disjoint?(ids, reserved),
         do: {:ok, ids},
         else: (_ -> {:error, :invalid_cfb_chain})
  end

  defp exact_chain(_, _, _, _, _), do: {:error, :cfb_chain_limit}

  defp chain(table, start, limit, cap), do: chain(table, start, limit, cap, %{}, [])
  defp chain(_, @eoc, _, _, _, acc), do: {:ok, Enum.reverse(acc)}
  defp chain(_, _, _, 0, _, _), do: {:error, :cfb_chain_limit}

  defp chain(table, id, limit, cap, seen, acc) when id < limit and id < @difsect do
    case {entry(table, id), Map.has_key?(seen, id)} do
      {next, false} when is_integer(next) ->
        chain(table, next, limit, cap - 1, Map.put(seen, id, true), [id | acc])

      _ ->
        {:error, :invalid_cfb_chain}
    end
  end

  defp chain(_, _, _, _, _, _), do: {:error, :invalid_cfb_chain}

  defp entry(table, id) when id >= 0 and id * 4 + 4 <= byte_size(table) do
    <<n::little-32>> = binary_part(table, id * 4, 4)
    n
  end

  defp entry(_, _), do: nil

  defp regular?(state, id), do: id < state.sector_count and id < @difsect

  defp sector(state, id),
    do: binary_part(state.file, (id + 1) * state.sector_size, state.sector_size)

  defp sectors(state, ids), do: ids |> Enum.map(&sector(state, &1)) |> IO.iodata_to_binary()
  defp ceil_div(n, d), do: div(n + d - 1, d)
  defp reserve(set, ids), do: Enum.reduce(ids, set, &Map.put(&2, &1, true))
  defp disjoint?(ids, set), do: Enum.all?(ids, &(not Map.has_key?(set, &1)))

  @doc "Checks whether two selected stream views reuse the same allocation units."
  @spec overlap?(map(), map()) :: boolean()
  def overlap?(%{mini: mini, chain: a}, %{mini: mini, chain: b}),
    do: not disjoint?(Tuple.to_list(a), reserve(%{}, Tuple.to_list(b)))

  def overlap?(_, _), do: false

  @doc "Reads an exact bounded range from a selected stream; never reads an unrelated stream."
  @spec read(map(), non_neg_integer(), non_neg_integer()) :: binary() | nil
  def read(view, offset, length)
      when is_integer(offset) and is_integer(length) and offset >= 0 and length >= 0 and
             length <= @max_range and
             offset + length <= view.item.size do
    if length == 0 do
      <<>>
    else
      first = div(offset, view.unit)
      last = div(offset + length - 1, view.unit)
      data = first..last |> Enum.map(&unit(view, &1)) |> IO.iodata_to_binary()
      binary_part(data, rem(offset, view.unit), length)
    end
  end

  def read(_, _, _), do: nil

  defp unit(%{mini: false} = view, n), do: sector(view.state, elem(view.chain, n))

  defp unit(%{mini: true} = view, n) do
    offset = elem(view.chain, n) * 64
    id = elem(view.state.root_chain, div(offset, view.state.sector_size))
    binary_part(sector(view.state, id), rem(offset, view.state.sector_size), 64)
  end

  @doc "Returns bounded CFB header and directory descriptors, excluding embedded stream contents."
  @spec inventory(map()) :: map()
  def inventory(state) do
    items =
      Enum.map(state.reachable, fn {id, parent} -> {Map.fetch!(state.entries, id), parent} end)

    root_items = state.roots |> Map.values() |> Enum.sort_by(& &1.index)

    %{
      version: state.version,
      minor_version: state.minor_version,
      sector_size: state.sector_size,
      mini_sector_size: 64,
      sector_count: state.sector_count,
      fat_sector_count: state.fat_sector_count,
      difat_sector_count: state.difat_sector_count,
      minifat_sector_count: state.minifat_sector_count,
      entry_count: length(items),
      stream_count: Enum.count(items, fn {item, _} -> item.kind == :stream end),
      storage_count: Enum.count(items, fn {item, _} -> item.kind == :storage end),
      root_streams: Enum.map(root_items, &descriptor/1),
      root_storage: descriptor(state.root),
      object_pool_present: Map.has_key?(state.roots, "objectpool"),
      embedded_object_storage_count: object_count(state, items),
      macro_storage_present:
        Enum.any?(items, fn {item, _} ->
          item.kind == :storage and
            String.downcase(item.name) in ["macros", "vba", "_vba_project_cur"]
        end)
    }
  end

  defp descriptor(item) do
    item
    |> Map.take([:name, :kind, :size, :clsid, :flags, :created_filetime, :modified_filetime])
    |> Map.put(:created_utc, OLEPS.filetime(item.created_filetime).utc)
    |> Map.put(:modified_utc, OLEPS.filetime(item.modified_filetime).utc)
  end

  defp object_count(state, items) do
    case state.roots["objectpool"] do
      %{kind: :storage, index: id} ->
        Enum.count(items, fn {item, parent} -> parent == id and item.kind == :storage end)

      _ ->
        0
    end
  end
end
