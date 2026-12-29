defmodule FormatParser.Data.SQLiteHeader do
  @moduledoc "SQLite 3 database header, page geometry and bounded page addressing."
  import Bitwise
  @pending_byte 0x40000000

  @doc "Decodes the 100-byte SQLite header, including the trust rule for declared database size."
  @spec parse(binary()) :: {:ok, map()} | {:error, atom()}
  def parse(
        <<"SQLite format 3", 0, page::16, write, read, reserved, max_frac, min_frac, leaf_frac,
          change::32, declared::32, trunk::32, free::32, cookie::32, schema::32, cache::signed-32,
          largest::32, encoding::32, user::signed-32, incremental::32, application::32,
          expansion::binary-size(20), valid_for::32, sqlite_version::32, _::binary>> = file
      ) do
    size = if page == 1, do: 65_536, else: page

    if valid_page_size?(size) and size - reserved >= 480 do
      physical = div(byte_size(file), size)
      trusted = declared > 0 and valid_for == change
      pages = if trusted, do: min(declared, physical), else: physical

      header = %{
        page_size: size,
        raw_page_size: page,
        reserved_bytes: reserved,
        usable_size: size - reserved,
        write_version: write,
        read_version: read,
        journal_mode: journal_mode(write, read),
        payload_fractions: %{maximum: max_frac, minimum: min_frac, leaf: leaf_frac},
        file_change_counter: change,
        declared_page_count: declared,
        declared_page_count_valid: trusted,
        physical_page_count: physical,
        accessible_page_count: pages,
        trailing_bytes: rem(byte_size(file), size),
        first_freelist_trunk: trunk,
        freelist_page_count: free,
        schema_cookie: cookie,
        schema_format: schema,
        default_cache_size: cache,
        largest_root_page: largest,
        encoding_code: encoding,
        encoding: encoding(encoding),
        user_version: user,
        incremental_vacuum: incremental,
        auto_vacuum: auto_vacuum(largest, incremental),
        application_id: application,
        expansion_reserved_zero: expansion == <<0::160>>,
        version_valid_for: valid_for,
        sqlite_version_number: sqlite_version,
        sqlite_version: version(sqlite_version),
        pending_byte_page: div(@pending_byte, size) + 1
      }

      {:ok, Map.put(header, :warnings, warnings(header))}
    else
      {:error, :invalid_sqlite_page_size}
    end
  end

  def parse(_), do: {:error, :invalid_or_truncated_sqlite_header}

  defp valid_page_size?(size), do: size >= 512 and size <= 65_536 and (size &&& size - 1) == 0
  defp journal_mode(1, 1), do: :rollback
  defp journal_mode(2, 2), do: :wal
  defp journal_mode(_, _), do: :unknown
  defp encoding(0), do: :unset
  defp encoding(1), do: :utf8
  defp encoding(2), do: :utf16le
  defp encoding(3), do: :utf16be
  defp encoding(_), do: :unknown
  defp auto_vacuum(0, _), do: :none
  defp auto_vacuum(_, 0), do: :full
  defp auto_vacuum(_, _), do: :incremental
  defp version(0), do: nil

  defp version(number),
    do: "#{div(number, 1_000_000)}.#{div(rem(number, 1_000_000), 1000)}.#{rem(number, 1000)}"

  defp warnings(h) do
    []
    |> note(h.trailing_bytes != 0, :sqlite_partial_page)
    |> note(
      h.declared_page_count_valid and h.declared_page_count != h.physical_page_count,
      :sqlite_declared_page_count_mismatch
    )
    |> note(
      h.read_version not in [1, 2] or h.write_version not in [1, 2] or
        h.read_version != h.write_version,
      :sqlite_unsupported_journal_format
    )
    |> note(
      h.payload_fractions != %{maximum: 64, minimum: 32, leaf: 32},
      :sqlite_invalid_payload_fractions
    )
    |> note(h.schema_format not in 0..4, :sqlite_unknown_schema_format)
    |> note(h.encoding == :unknown, :sqlite_unknown_encoding)
    |> note(not h.expansion_reserved_zero, :sqlite_reserved_header_bytes)
    |> note(
      h.largest_root_page > h.accessible_page_count or
        (h.largest_root_page == 0 and h.incremental_vacuum != 0),
      :sqlite_invalid_auto_vacuum
    )
    |> note(h.freelist_page_count >= h.accessible_page_count, :sqlite_invalid_freelist_count)
  end

  defp note(warnings, true, issue), do: [issue | warnings]
  defp note(warnings, _, _), do: warnings

  @doc "Validates a page number against physical/declared pages, excluding lock and pointer-map pages."
  @spec valid_page?(map(), term()) :: boolean()
  def valid_page?(h, page) when is_integer(page),
    do:
      page >= 1 and page <= h.accessible_page_count and page != h.pending_byte_page and
        not pointer_map?(h, page)

  def valid_page?(_, _), do: false

  @doc "Returns the usable bytes of a validated supplied page, without reserved bytes."
  @spec page(binary(), map(), term()) :: binary() | nil
  def page(file, header, page) do
    if valid_page?(header, page),
      do: binary_part(file, (page - 1) * header.page_size, header.usable_size)
  end

  @doc "Computes pointer-map page location from auto-vacuum geometry (no page content is read)."
  @spec pointer_map?(map(), integer()) :: boolean()
  def pointer_map?(%{auto_vacuum: :none}, _), do: false
  def pointer_map?(_, page) when page < 2, do: false

  def pointer_map?(h, page) do
    interval = div(h.usable_size, 5) + 1
    nominal = div(page - 2, interval) * interval + 2
    actual = if nominal == h.pending_byte_page, do: nominal + 1, else: nominal
    actual == page
  end

  @doc "Describes computed pointer-map geometry without inspecting pointer-map contents."
  @spec pointer_maps(map()) :: map()
  def pointer_maps(%{auto_vacuum: :none}), do: %{present: false, page_count: 0}

  def pointer_maps(h) do
    capacity = div(h.usable_size, 5)
    interval = capacity + 1

    count =
      if h.accessible_page_count < 2, do: 0, else: div(h.accessible_page_count - 2, interval) + 1

    last = if count > 0, do: (count - 1) * interval + 2, else: nil

    count =
      if last == h.pending_byte_page and last == h.accessible_page_count,
        do: count - 1,
        else: count

    %{
      present: true,
      first_page: 2,
      page_count: count,
      entries_per_page: capacity,
      page_interval: interval,
      contents_read: false
    }
  end
end
