defmodule FormatParser.Document.PDFXRef do
  @moduledoc """
  PDF cross-reference tables and streams, including hybrid and incremental
  revisions. Entries from newer revisions (including free entries) take
  precedence. Offsets and compressed object indexes are never guessed.
  """
  alias FormatParser.Document.{PDFStream, PDFSyntax}
  @entry_limit 100_000
  @revision_limit 32
  @window 8 * 1024 * 1024

  @doc "Reads the bounded cross-reference chain from the final startxref marker."
  @spec read(binary()) :: map()
  def read(file) do
    case startxref(file) do
      nil ->
        %{entries: %{}, trailer: %{}, revisions: [], complete: false, startxref: nil}

      offset ->
        {entries, trailer, revisions, complete} =
          revisions(file, offset, %{}, %{}, [], [], @entry_limit)

        %{
          entries: entries,
          trailer: trailer,
          revisions: revisions,
          complete: complete,
          startxref: offset
        }
    end
  end

  defp startxref(file) do
    size = min(byte_size(file), 131_072)
    tail = binary_part(file, byte_size(file) - size, size)
    # Anchor the selected marker to an EOF marker, not arbitrary document streams.
    case Regex.scan(
           ~r/startxref[\x00\x09\x0A\x0C\x0D\x20]+([0-9]{1,20})[\x00\x09\x0A\x0C\x0D\x20]+%%EOF/,
           tail
         )
         |> List.last() do
      [_, offset] -> String.to_integer(offset)
      _ -> nil
    end
  end

  defp revisions(_, nil, entries, trailer, acc, _, _),
    do: {entries, trailer, Enum.reverse(acc), true}

  defp revisions(_, _, entries, trailer, acc, _, 0),
    do: {entries, trailer, Enum.reverse(acc), false}

  defp revisions(file, offset, entries, trailer, acc, seen, budget) do
    if offset in seen or length(acc) >= @revision_limit do
      {entries, trailer, Enum.reverse(acc), false}
    else
      revision_section(file, offset, entries, trailer, acc, seen, budget)
    end
  end

  defp revision_section(file, offset, entries, trailer, acc, seen, budget) do
    case section(file, offset, budget) do
      {:ok, section} ->
        combined = Map.merge(section.entries, entries)
        merged = Map.merge(section.trailer, trailer)
        record = Map.take(section, [:kind, :offset, :count, :hybrid_offset, :complete])

        if section.complete do
          revisions(
            file,
            section.trailer["Prev"],
            combined,
            merged,
            [record | acc],
            [offset | seen],
            budget - section.count
          )
        else
          {combined, merged, Enum.reverse([record | acc]), false}
        end

      _ ->
        {entries, trailer, Enum.reverse(acc), false}
    end
  end

  defp section(file, offset, budget)
       when is_integer(offset) and offset >= 0 and offset < byte_size(file) do
    data = binary_part(file, offset, min(@window, byte_size(file) - offset))

    case PDFSyntax.token(data) do
      {:ok, "xref", rest} -> table(file, rest, offset, budget)
      _ -> stream(file, offset, budget)
    end
  end

  defp section(_, _, _), do: :error

  defp table(file, data, offset, budget) do
    case subsections(data, budget, %{}, 0) do
      {:ok, entries, trailer, count, complete} ->
        section = %{
          kind: :table,
          offset: offset,
          entries: entries,
          trailer: trailer,
          count: count,
          complete: complete
        }

        hybrid(file, section, budget - count)

      _ ->
        :error
    end
  end

  defp subsections(data, budget, entries, count) do
    case PDFSyntax.token(data) do
      {:ok, "trailer", rest} ->
        case PDFSyntax.value(rest) do
          {:ok, trailer, _} when is_map(trailer) -> {:ok, entries, trailer, count, true}
          _ -> :error
        end

      _ when budget > 0 ->
        with {:ok, first, tail} <- PDFSyntax.unsigned(data),
             {:ok, n, tail} <- PDFSyntax.unsigned(tail),
             true <- n > 0 and n <= budget,
             {:ok, values, rest} <- rows(tail, first, n, entries) do
          subsections(rest, budget - n, values, count + n)
        else
          _ -> {:ok, entries, %{}, count, false}
        end

      _ ->
        {:ok, entries, %{}, count, false}
    end
  end

  defp rows(data, _, 0, entries), do: {:ok, entries, data}

  defp rows(data, number, count, entries) do
    with {:ok, offset, rest} <- PDFSyntax.unsigned(data),
         {:ok, generation, rest} <- PDFSyntax.unsigned(rest),
         {:ok, flag, tail} when flag in ["n", "f"] <- PDFSyntax.token(rest) do
      entry =
        if flag == "n" and generation <= 65_535, do: {:plain, offset, generation}, else: :free

      rows(tail, number + 1, count - 1, Map.put(entries, number, entry))
    else
      _ -> :error
    end
  end

  defp hybrid(file, %{trailer: %{"XRefStm" => offset}} = section, budget) do
    case stream(file, offset, budget) do
      {:ok, extra} ->
        %{
          section
          | entries: Map.merge(section.entries, extra.entries),
            trailer: Map.merge(extra.trailer, section.trailer),
            count: section.count + extra.count,
            complete: section.complete and extra.complete
        }
        |> Map.put(:hybrid_offset, offset)
        |> then(&{:ok, &1})

      _ ->
        {:ok, Map.merge(section, %{complete: false, hybrid_offset: offset})}
    end
  end

  defp hybrid(_, section, _), do: {:ok, section}

  defp stream(file, offset, budget) do
    with {:ok,
          %{
            value:
              %{"Type" => {:name, "XRef"}, "W" => widths, "Size" => size, "Length" => length} =
                dict,
            stream_offset: stream_offset
          } = object}
         when is_integer(stream_offset) and is_integer(size) and size >= 0 <-
           PDFSyntax.indirect(file, offset),
         true <- valid_widths?(widths),
         {:ok, ranges, count} <- ranges(Map.get(dict, "Index", [0, size]), budget),
         {:ok, data} <- PDFStream.decode(file, object, length) do
      {entries, complete} = stream_rows(data, widths, ranges, %{})

      {:ok,
       %{
         kind: :stream,
         offset: offset,
         entries: entries,
         trailer: dict,
         count: count,
         complete: complete
       }}
    else
      _ -> :error
    end
  end

  defp valid_widths?([a, b, c]),
    do: Enum.all?([a, b, c], &(is_integer(&1) and &1 in 0..8)) and a + b + c > 0

  defp valid_widths?(_), do: false
  defp ranges(values, budget) when is_list(values), do: ranges(values, budget, [], 0)
  defp ranges(_, _), do: :error
  defp ranges([], _, acc, count), do: {:ok, Enum.reverse(acc), count}

  defp ranges([first, n | rest], budget, acc, count)
       when is_integer(first) and first >= 0 and is_integer(n) and n >= 0 and n <= budget,
       do: ranges(rest, budget - n, [{first, n} | acc], count + n)

  defp ranges(_, _, _, _), do: :error

  defp stream_rows(_, _, [], entries), do: {entries, true}

  defp stream_rows(data, widths, [{first, n} | rest], entries) do
    case read_stream_rows(data, widths, first, n, entries) do
      {:ok, tail, entries} -> stream_rows(tail, widths, rest, entries)
      {:partial, entries} -> {entries, false}
    end
  end

  defp read_stream_rows(data, _, _, 0, entries), do: {:ok, data, entries}

  defp read_stream_rows(data, [a, b, c] = widths, number, count, entries)
       when byte_size(data) >= a + b + c do
    <<type::unsigned-size(a * 8), second::unsigned-size(b * 8), third::unsigned-size(c * 8),
      tail::binary>> = data

    entry = stream_entry(if(a == 0, do: 1, else: type), second, third)
    read_stream_rows(tail, widths, number + 1, count - 1, Map.put(entries, number, entry))
  end

  defp read_stream_rows(_, _, _, _, entries), do: {:partial, entries}

  defp stream_entry(1, offset, generation) when generation <= 65_535,
    do: {:plain, offset, generation}

  defp stream_entry(2, object, index), do: {:compressed, object, index}
  defp stream_entry(_, _, _), do: :free
end
