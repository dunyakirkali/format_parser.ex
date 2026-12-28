defmodule FormatParser.Document.DOC do
  @moduledoc """
  Word Binary File Format metadata from CFB directory, Word FIB/table stream
  and standard OLE property sets. No text pieces or embedded payloads read.
  """
  import Bitwise
  alias FormatParser.Document
  alias FormatParser.Document.{CFB, DOCFib, DOCTables, OLEPS}

  @doc "Identifies a CFB Word document by its root WordDocument stream and FIB signature."
  @spec parse(binary()) :: Document.t() | {:error, binary()}
  def parse(file) do
    with {:ok, cfb} <- CFB.open(file),
         {:ok, word} <- CFB.stream(cfb, "WordDocument"),
         {:ok, fib, pairs, warnings} <- DOCFib.read(word) do
      build(cfb, word, fib, pairs, warnings)
    else
      _ -> {:error, file}
    end
  end

  defp build(cfb, word, fib, pairs, warnings) do
    {tables, table_view, table_warnings} = tables(cfb, word, fib, pairs)
    {sets, ps_warnings} = properties(cfb, Enum.reject([word, table_view], &is_nil/1))
    inventory = CFB.inventory(cfb)
    warnings = Enum.uniq(cfb.warnings ++ warnings ++ ps_warnings ++ table_warnings)
    summary = get_set(sets, :summary)
    doc_summary = get_set(sets, :document_summary)

    %Document{
      format: :doc,
      intrinsics: %{
        version: fib.version,
        fib: fib,
        container: inventory,
        properties: %{
          summary: summary,
          document_summary: doc_summary,
          custom: get_set(sets, :custom)
        },
        property_sets: sets,
        tables: tables,
        security: security(fib, summary, doc_summary, tables, inventory),
        complete: warnings == [],
        warnings: warnings
      }
    }
  end

  defp properties(cfb, reserved) do
    {sets, warnings, _} =
      Enum.reduce(
        ["\x05SummaryInformation", "\x05DocumentSummaryInformation"],
        {[], [], reserved},
        fn name, {acc, warnings, views} ->
          case CFB.root_entry(cfb, name) do
            nil -> {acc, warnings, views}
            _ -> read_property_stream(cfb, name, acc, warnings, views)
          end
        end
      )

    {sets, warnings}
  end

  defp read_property_stream(cfb, name, acc, warnings, views) do
    case CFB.stream(cfb, name) do
      {:ok, stream} ->
        if Enum.any?(views, &CFB.overlap?(&1, stream)) do
          {acc, [{name, :overlapping_cfb_stream} | warnings], views}
        else
          {sets, ws} = parse_properties(stream, name)
          {acc ++ sets, warnings ++ ws, [stream | views]}
        end

      {:error, reason} ->
        {acc, [{name, reason} | warnings], views}
    end
  end

  defp parse_properties(stream, name) do
    case CFB.read(stream, 0, stream.item.size) do
      data when is_binary(data) ->
        {sets, warnings} = OLEPS.parse(data)

        allowed =
          if name == "\x05SummaryInformation", do: [:summary], else: [:document_summary, :custom]

        selected = Enum.filter(sets, &(&1.kind in allowed))

        warnings =
          if length(selected) == length(sets),
            do: warnings,
            else: [:unexpected_oleps_set | warnings]

        {selected, warnings}

      _ ->
        {[], [:word_property_stream_limit]}
    end
  end

  defp get_set(sets, kind) do
    case Enum.find(sets, &(&1.kind == kind)) do
      nil -> %{}
      set -> set.properties
    end
  end

  defp tables(_, _, %{encrypted: true}, _), do: {%{}, nil, []}
  defp tables(_, _, _, pairs) when map_size(pairs) == 0, do: {%{}, nil, []}

  defp tables(cfb, word, fib, pairs) do
    case CFB.stream(cfb, fib.table_stream) do
      {:ok, table} ->
        if CFB.overlap?(word, table) do
          {%{}, nil, [{fib.table_stream, :overlapping_cfb_stream}]}
        else
          {values, warnings} = DOCTables.read(word, table, fib, pairs)
          {values, table, warnings}
        end

      {:error, reason} ->
        {%{}, nil, [{fib.table_stream, reason}]}
    end
  end

  defp security(fib, summary, doc_summary, tables, inventory) do
    flags = get_in(summary, [:security, :value])
    dop = get_in(tables, [:document_properties, :settings]) || %{}

    %{
      encrypted: fib.encrypted,
      obfuscated: fib.obfuscated,
      write_reservation: fib.write_reservation,
      read_only_recommended: fib.read_only_recommended or flag(flags, 2),
      read_only_enforced: flag(flags, 4),
      password_protected_indicated: flag(flags, 1),
      annotations_locked: flag(flags, 8),
      document_protection:
        Map.take(dop, [:form_protection, :comments_locked, :revision_lock, :vba_project_locked]),
      macros_present: inventory.macro_storage_present,
      embedded_objects_indicated: inventory.object_pool_present,
      digital_signature_present: Map.has_key?(doc_summary, :digital_signature)
    }
  end

  defp flag(n, mask) when is_integer(n), do: band(n, mask) != 0
  defp flag(_, _), do: false
end
