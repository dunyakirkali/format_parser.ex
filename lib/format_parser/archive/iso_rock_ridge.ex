defmodule FormatParser.Archive.IsoRockRidge do
  @moduledoc """
  Bounded SUSP and Rock Ridge (RRIP) system-use metadata parser.

  Continuation areas are checked against the supplied ISO bytes and bounded
  by per-record bytes, entries, depth and non-overlapping extents. Names,
  POSIX attributes, timestamps, symbolic links and relocated directory
  references are inert metadata; no path or relocation is followed here.
  """

  import Bitwise

  @max_continuation_bytes 64 * 1024
  @max_areas 8
  @max_entries 512
  @max_text 4096
  @max_warnings 128
  @rr ["PX", "PN", "NM", "SL", "TF", "CL", "PL", "RE", "RR"]
  @time_keys [
    :created_at,
    :modified_at,
    :accessed_at,
    :attribute_changed_at,
    :backed_up_at,
    :expires_at,
    :effective_at
  ]

  @doc "Discover an exact root SUSP SP indicator and its skip count."
  @spec discover_skip(binary()) :: {:ok, map()} | :none
  def discover_skip(bytes) when is_binary(bytes) and byte_size(bytes) <= 255 do
    case :binary.matches(bytes, <<"SP", 7, 1, 0xBE, 0xEF>>) do
      [] -> :none
      positions -> discover_sp(bytes, positions)
    end
  end

  def discover_skip(_), do: :none

  defp discover_sp(_, []), do: :none

  defp discover_sp(bytes, [{offset, 6} | rest]) when offset + 6 < byte_size(bytes) do
    skip = :binary.at(bytes, offset + 6)

    if offset == 0 or offset == skip,
      do: {:ok, %{skip_bytes: skip, root_skip_bytes: offset}},
      else: discover_sp(bytes, rest)
  end

  defp discover_sp(bytes, [_ | rest]), do: discover_sp(bytes, rest)

  @doc "Parse one system-use area plus bounded in-volume SUSP continuation metadata."
  @spec parse(binary(), binary(), pos_integer(), non_neg_integer(), non_neg_integer()) :: map()
  def parse(file, system_use, block_size, skip, remaining_budget \\ @max_continuation_bytes)

  def parse(file, system_use, block_size, skip, remaining_budget)
      when is_binary(file) and is_binary(system_use) and byte_size(system_use) <= 255 and
             block_size in 1..65_536 and
             is_integer(skip) and skip >= 0 and is_integer(remaining_budget) and
             remaining_budget >= 0 do
    state = initial(file, block_size, min(remaining_budget, @max_continuation_bytes))

    state =
      if skip <= byte_size(system_use) do
        bytes = binary_part(system_use, skip, byte_size(system_use) - skip)
        area(state, bytes, :system_use, nil)
      else
        warn(state, :iso_susp_invalid_skip)
      end

    finish(state)
  end

  def parse(_, _, _, _, _), do: %{metadata() | warnings: [:iso_susp_invalid_area]}

  defp metadata do
    %{
      name: nil,
      symlink: nil,
      symlink_components: [],
      posix: nil,
      device: nil,
      timestamps: %{},
      child_link_lba: nil,
      parent_link_lba: nil,
      relocated: false,
      rr_flags: nil,
      sharing: nil,
      extensions: [],
      extension_selector: nil,
      rock_ridge: false,
      entries: [],
      continuations: [],
      continuation_bytes: 0,
      warnings: []
    }
  end

  defp initial(file, block_size, budget) do
    %{
      file: file,
      block_size: block_size,
      budget: budget,
      metadata: metadata(),
      warnings: [],
      entries: [],
      entry_count: 0,
      continuations: [],
      continuation_bytes: 0,
      nm: [],
      nm_size: 0,
      nm_open: false,
      nm_seen: false,
      nm_failed: false,
      sl: [],
      sl_partial: <<>>,
      sl_size: 0,
      sl_open: false,
      sl_seen: false,
      sl_failed: false
    }
  end

  defp area(%{entry_count: count} = state, _, _, _) when count >= @max_entries,
    do: warn(state, :iso_susp_entry_limit)

  defp area(state, <<>>, _, pending), do: follow(state, pending)

  defp area(state, <<0, _::binary>> = bytes, _, pending) do
    state =
      if bytes == :binary.copy(<<0>>, byte_size(bytes)),
        do: state,
        else: warn(state, :iso_susp_truncated_entry)

    follow(state, pending)
  end

  defp area(state, <<id::binary-size(2), length, version, rest::binary>>, source, pending)
       when length >= 4 and length - 4 <= byte_size(rest) do
    size = length - 4
    body = binary_part(rest, 0, size)
    tail = binary_part(rest, size, byte_size(rest) - size)
    entry = %{id: signature(id), length: length, version: version, source: source}
    state = %{state | entries: [entry | state.entries], entry_count: state.entry_count + 1}
    dispatch(state, id, version, body, tail, source, pending)
  end

  defp area(state, _, _, _), do: warn(state, :iso_susp_invalid_entry_length)

  defp signature(id) do
    if Enum.all?(:binary.bin_to_list(id), &(&1 in 32..126)),
      do: :binary.copy(id),
      else: Base.encode16(id, case: :lower)
  end

  defp dispatch(state, "ST", 1, <<>>, _, _, pending), do: follow(state, pending)

  defp dispatch(state, "CE", 1, body, tail, source, pending) do
    {state, continuation} = continuation(state, body, pending)
    area(state, tail, source, continuation)
  end

  defp dispatch(state, id, 1, body, tail, source, pending) do
    area(decode(state, id, body), tail, source, pending)
  end

  defp dispatch(state, _, _, _, tail, source, pending),
    do: area(warn(state, :iso_susp_unsupported_entry_version), tail, source, pending)

  defp continuation(state, _, pending) when not is_nil(pending),
    do: {warn(state, :iso_susp_duplicate_continuation), pending}

  defp continuation(
         state,
         <<lba::binary-size(8), offset::binary-size(8), length::binary-size(8)>>,
         nil
       ) do
    with {:ok, lba} <- both(lba),
         {:ok, offset} <- both(offset),
         {:ok, length} <- both(length),
         true <- offset < state.block_size and length > 0 do
      absolute = lba * state.block_size + offset
      {state, %{lba: lba, offset: offset, length: length, absolute_offset: absolute}}
    else
      _ -> {warn(state, :iso_susp_invalid_continuation), nil}
    end
  end

  defp continuation(state, _, _), do: {warn(state, :iso_susp_invalid_continuation), nil}

  defp follow(state, nil), do: state

  defp follow(state, continuation) do
    case continuation_extent(state, continuation) do
      :ok ->
        bytes = binary_part(state.file, continuation.absolute_offset, continuation.length)

        state = %{
          state
          | continuations: [continuation | state.continuations],
            continuation_bytes: state.continuation_bytes + continuation.length
        }

        area(state, bytes, :continuation, nil)

      {:error, reason} ->
        warn(state, reason)
    end
  end

  defp continuation_extent(state, continuation) do
    cond do
      length(state.continuations) >= @max_areas ->
        {:error, :iso_susp_continuation_depth}

      state.continuation_bytes + continuation.length > state.budget ->
        {:error, :iso_susp_continuation_limit}

      continuation.absolute_offset + continuation.length > byte_size(state.file) ->
        {:error, :iso_susp_continuation_bounds}

      Enum.any?(state.continuations, &overlap?(&1, continuation)) ->
        {:error, :iso_susp_continuation_cycle}

      true ->
        :ok
    end
  end

  defp overlap?(a, b),
    do:
      a.absolute_offset < b.absolute_offset + b.length and
        b.absolute_offset < a.absolute_offset + a.length

  defp decode(state, "SP", <<0xBE, 0xEF, skip>>),
    do: put(state, :sharing, %{skip_bytes: skip})

  defp decode(state, "SP", _), do: warn(state, :iso_susp_invalid_sp)
  defp decode(state, "ER", body), do: extension(state, body)
  defp decode(state, "ES", <<sequence>>), do: put(state, :extension_selector, sequence)
  defp decode(state, "ST", _), do: warn(state, :iso_susp_invalid_terminator)
  defp decode(state, id, body) when id in @rr, do: rock_ridge(state, id, body)
  defp decode(state, _, _), do: state

  defp extension(
         state,
         <<identifier_length, descriptor_length, source_length, version, rest::binary>>
       )
       when byte_size(rest) == identifier_length + descriptor_length + source_length and
              identifier_length > 0 do
    identifier = binary_part(rest, 0, identifier_length)
    descriptor = binary_part(rest, identifier_length, descriptor_length)
    source = binary_part(rest, identifier_length + descriptor_length, source_length)

    item = %{
      identifier: text(identifier),
      descriptor: text(descriptor),
      source: text(source),
      version: version
    }

    metadata = state.metadata
    recognized = item.identifier in ["RRIP_1991A", "IEEE_P1282", "IEEE_1282"]

    %{
      state
      | metadata: %{
          metadata
          | extensions: [item | metadata.extensions],
            rock_ridge: metadata.rock_ridge or recognized
        }
    }
  end

  defp extension(state, _), do: warn(state, :iso_susp_invalid_extension)

  defp rock_ridge(state, "PX", body) do
    case posix(body) do
      {:ok, value} -> put_rr(state, :posix, value)
      :error -> warn(state, :iso_rr_invalid_posix)
    end
  end

  defp rock_ridge(state, "PN", <<high::binary-size(8), low::binary-size(8)>>) do
    with {:ok, high} <- both(high),
         {:ok, low} <- both(low) do
      put_rr(state, :device, %{high: high, low: low, raw: (high <<< 32) + low})
    else
      _ -> warn(state, :iso_rr_invalid_device)
    end
  end

  defp rock_ridge(state, "PN", _), do: warn(state, :iso_rr_invalid_device)
  defp rock_ridge(state, "NM", body), do: name(state, body)
  defp rock_ridge(state, "SL", body), do: link(state, body)
  defp rock_ridge(state, "TF", body), do: times(state, body)
  defp rock_ridge(state, "CL", body), do: relocation(state, :child_link_lba, body)
  defp rock_ridge(state, "PL", body), do: relocation(state, :parent_link_lba, body)
  defp rock_ridge(state, "RE", <<>>), do: mark_rr(update_metadata(state, :relocated, true))
  defp rock_ridge(state, "RE", _), do: warn(state, :iso_rr_invalid_relocation)
  defp rock_ridge(state, "RR", <<flags>>), do: put_rr(state, :rr_flags, rr_flags(flags))
  defp rock_ridge(state, _, _), do: warn(state, :iso_rr_invalid_entry)

  defp rr_flags(flags) do
    [:px, :pn, :sl, :nm, :cl, :pl, :re, :tf]
    |> Enum.with_index()
    |> Map.new(fn {key, index} -> {key, band(flags, 1 <<< index) != 0} end)
    |> Map.put(:raw, flags)
  end

  defp both(<<little::little-32, big::big-32>>) when little == big, do: {:ok, little}
  defp both(_), do: :error

  defp posix(
         <<mode::binary-size(8), links::binary-size(8), uid::binary-size(8), gid::binary-size(8),
           tail::binary>>
       ) do
    with {:ok, mode} <- both(mode),
         {:ok, links} <- both(links),
         {:ok, uid} <- both(uid),
         {:ok, gid} <- both(gid),
         {:ok, serial} <- serial(tail) do
      {:ok,
       %{
         mode: mode,
         permissions: band(mode, 0o7777),
         kind: kind(mode),
         link_count: links,
         uid: uid,
         gid: gid,
         serial: serial
       }}
    end
  end

  defp posix(_), do: :error
  defp serial(<<>>), do: {:ok, nil}
  defp serial(bytes), do: both(bytes)

  defp kind(mode) do
    Map.get(
      %{
        0x1000 => :fifo,
        0x2000 => :character_device,
        0x4000 => :directory,
        0x6000 => :block_device,
        0x8000 => :file,
        0xA000 => :symlink,
        0xC000 => :socket
      },
      band(mode, 0xF000),
      :unknown
    )
  end

  defp relocation(state, key, body) do
    case both(body) do
      {:ok, lba} -> put_rr(state, key, lba)
      _ -> warn(state, :iso_rr_invalid_relocation)
    end
  end

  defp name(%{nm_seen: true, nm_open: false} = state, _),
    do: warn(state, :iso_rr_duplicate_name)

  defp name(state, <<flags, part::binary>>) when flags in [0, 1] and byte_size(part) > 0 do
    if state.nm_size + byte_size(part) <= @max_text do
      mark_rr(%{
        state
        | nm: [part | state.nm],
          nm_open: flags == 1,
          nm_seen: true,
          nm_size: state.nm_size + byte_size(part)
      })
    else
      invalid_name(state)
    end
  end

  defp name(%{nm_seen: false} = state, <<flags>>) when flags in [2, 4] do
    name = if flags == 2, do: ".", else: ".."
    mark_rr(%{state | nm: [name], nm_seen: true, nm_open: false, nm_size: byte_size(name)})
  end

  defp name(state, _), do: invalid_name(state)

  defp invalid_name(state),
    do: warn(%{state | nm_failed: true}, :iso_rr_invalid_name)

  defp link(%{sl_seen: true, sl_open: false} = state, _),
    do: warn(state, :iso_rr_duplicate_symlink)

  defp link(state, <<flags, parts::binary>>) when flags in [0, 1] and byte_size(parts) > 0 do
    state = components(%{state | sl_seen: true, sl_open: flags == 1}, parts)

    if state.sl_open or state.sl_partial == <<>>,
      do: mark_rr(state),
      else: invalid_link(state)
  end

  defp link(state, _), do: invalid_link(state)

  defp components(%{sl_failed: true} = state, _), do: state
  defp components(state, <<>>), do: state

  defp components(state, <<flag, length, rest::binary>>) when length <= byte_size(rest) do
    content = binary_part(rest, 0, length)
    tail = binary_part(rest, length, byte_size(rest) - length)
    components(component(state, flag, content), tail)
  end

  defp components(state, _), do: invalid_link(state)

  defp component(state, flag, content) when flag in [0, 1] and byte_size(content) > 0 do
    size = state.sl_size + byte_size(content) + 1

    if size <= @max_text do
      complete_component(%{state | sl_size: size}, flag, state.sl_partial <> content)
    else
      invalid_link(state)
    end
  end

  defp component(%{sl_partial: <<>>} = state, flag, <<>>) when flag in [2, 4, 8, 16, 32] do
    {kind, content} =
      Map.fetch!(
        %{
          2 => {:current, "."},
          4 => {:parent, ".."},
          8 => {:root, "/"},
          16 => {:volume_root, nil},
          32 => {:host, nil}
        },
        flag
      )

    if state.sl_size + 3 <= @max_text do
      %{state | sl: [%{kind: kind, content: content} | state.sl], sl_size: state.sl_size + 3}
    else
      invalid_link(state)
    end
  end

  defp component(state, _, _), do: invalid_link(state)

  defp complete_component(state, 1, content), do: %{state | sl_partial: content}

  defp complete_component(state, 0, content),
    do: %{state | sl_partial: <<>>, sl: [%{kind: :name, content: content} | state.sl]}

  defp invalid_link(state), do: warn(%{state | sl_failed: true}, :iso_rr_invalid_symlink)

  defp times(state, <<flags, rest::binary>>) do
    width = if band(flags, 128) != 0, do: 17, else: 7

    keys =
      @time_keys
      |> Enum.with_index()
      |> Enum.filter(fn {_, index} -> band(flags, 1 <<< index) != 0 end)
      |> Enum.map(&elem(&1, 0))

    if byte_size(rest) == width * length(keys),
      do: timestamp_fields(mark_rr(state), keys, rest, width),
      else: warn(state, :iso_rr_invalid_timestamps)
  end

  defp times(state, _), do: warn(state, :iso_rr_invalid_timestamps)

  defp timestamp_fields(state, [], _, _), do: state

  defp timestamp_fields(state, [key | keys], bytes, width) do
    stamp = binary_part(bytes, 0, width)
    tail = binary_part(bytes, width, byte_size(bytes) - width)

    state =
      case timestamp(stamp) do
        {:ok, value} ->
          update_metadata(state, :timestamps, Map.put(state.metadata.timestamps, key, value))

        _ ->
          warn(state, :iso_rr_invalid_timestamp)
      end

    timestamp_fields(state, keys, tail, width)
  end

  defp timestamp(<<year, month, day, hour, minute, second, zone::signed-8>>) do
    date_time({year + 1900, month, day}, {hour, minute, second}, 0, zone, :second)
  end

  defp timestamp(
         <<year::binary-size(4), month::binary-size(2), day::binary-size(2), hour::binary-size(2),
           minute::binary-size(2), second::binary-size(2), fraction::binary-size(2),
           zone::signed-8>>
       ) do
    case Enum.map([year, month, day, hour, minute, second, fraction], &decimal/1) do
      [y, mo, d, h, m, s, f]
      when is_integer(y) and is_integer(mo) and is_integer(d) and
             is_integer(h) and is_integer(m) and is_integer(s) and is_integer(f) ->
        date_time({y, mo, d}, {h, m, s}, f * 10_000, zone, :centisecond)

      _ ->
        :error
    end
  end

  defp timestamp(_), do: :error

  defp decimal(bytes) do
    if Enum.all?(:binary.bin_to_list(bytes), &(&1 in ?0..?9)),
      do: String.to_integer(bytes),
      else: nil
  end

  defp date_time({year, month, day}, {hour, minute, second}, usec, zone, precision)
       when zone in -48..52 and year > 0 do
    with {:ok, date} <- Date.new(year, month, day),
         {:ok, clock} <-
           Time.new(hour, minute, second, {usec, if(precision == :second, do: 0, else: 2)}),
         {:ok, local} <- NaiveDateTime.new(date, clock),
         {:ok, local_utc} <- DateTime.from_naive(local, "Etc/UTC"),
         {:ok, utc} <-
           DateTime.from_unix(
             DateTime.to_unix(local_utc, :microsecond) - zone * 900_000_000,
             :microsecond
           ) do
      {:ok,
       %{datetime: utc, local_time: local, utc_offset_minutes: zone * 15, precision: precision}}
    else
      _ -> :error
    end
  end

  defp date_time(_, _, _, _, _), do: :error

  defp mark_rr(state), do: update_metadata(state, :rock_ridge, true)
  defp put_rr(state, key, value), do: put(mark_rr(state), key, value)

  defp put(state, key, value) do
    current = Map.fetch!(state.metadata, key)

    cond do
      is_nil(current) -> update_metadata(state, key, value)
      current == value -> state
      true -> warn(state, :iso_susp_duplicate_field)
    end
  end

  defp update_metadata(state, key, value),
    do: %{state | metadata: Map.put(state.metadata, key, value)}

  defp warn(%{warnings: warnings} = state, reason) when length(warnings) < @max_warnings,
    do: %{state | warnings: [reason | warnings]}

  defp warn(state, _), do: state

  defp text(bytes), do: if(String.valid?(bytes), do: :binary.copy(bytes))

  defp finish(state) do
    state = finish_name(state)
    state = finish_link(state)
    metadata = state.metadata

    %{
      metadata
      | entries: Enum.reverse(state.entries),
        continuations: Enum.reverse(state.continuations),
        continuation_bytes: state.continuation_bytes,
        extensions: Enum.reverse(metadata.extensions),
        warnings: Enum.uniq(Enum.reverse(state.warnings))
    }
  end

  defp finish_name(%{nm_seen: false} = state), do: state
  defp finish_name(%{nm_failed: true} = state), do: state
  defp finish_name(%{nm_open: true} = state), do: warn(state, :iso_rr_incomplete_name)

  defp finish_name(state) do
    name = state.nm |> Enum.reverse() |> IO.iodata_to_binary()

    if valid_component?(name),
      do: update_metadata(state, :name, :binary.copy(name)),
      else: warn(state, :iso_rr_invalid_name_encoding)
  end

  defp valid_component?(name),
    do: String.valid?(name) and :binary.match(name, ["/", <<0>>]) == :nomatch

  defp finish_link(%{sl_seen: false} = state), do: state

  defp finish_link(state) do
    parts = Enum.map(Enum.reverse(state.sl), &link_part/1)
    state = update_metadata(state, :symlink_components, parts)

    cond do
      state.sl_failed -> state
      state.sl_open or state.sl_partial != <<>> -> warn(state, :iso_rr_incomplete_symlink)
      Enum.any?(parts, &is_nil(&1.content)) -> warn(state, :iso_rr_opaque_symlink_component)
      true -> render_link(state, parts)
    end
  end

  defp link_part(%{kind: :name, content: raw} = part),
    do: %{part | content: if(valid_component?(raw), do: :binary.copy(raw))}

  defp link_part(part), do: part

  defp render_link(state, [%{kind: :root} | rest]), do: render_link(state, rest, "/")
  defp render_link(state, parts), do: render_link(state, parts, "")

  defp render_link(state, parts, prefix) do
    if Enum.any?(parts, &(&1.kind == :root)) do
      warn(state, :iso_rr_invalid_symlink)
    else
      target = prefix <> Enum.map_join(parts, "/", & &1.content)
      update_metadata(state, :symlink, target)
    end
  end
end
