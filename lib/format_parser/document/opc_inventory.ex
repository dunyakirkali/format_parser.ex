defmodule FormatParser.Document.OPCInventory do
  @moduledoc "Bounded package part inventory without reading media or executable payloads."
  alias FormatParser.Document.OPC

  @doc "Summarizes declared content types, sizes and selected part categories."
  @spec read(map(), map()) :: map()
  def read(zip, types) do
    entries = zip.entries |> Map.values() |> Enum.sort_by(& &1.name)

    summary =
      Enum.reduce(
        entries,
        %{
          compressed_bytes: 0,
          uncompressed_bytes: 0,
          content_type_counts: %{},
          media_parts: [],
          embedded_parts: [],
          macro_parts: [],
          signature_parts: [],
          custom_xml_parts: []
        },
        fn entry, acc ->
          type = OPC.content_type(types, entry.name)

          entry_summary = %{
            part: entry.name,
            content_type: type,
            size: entry.size,
            compressed_size: entry.compressed_size
          }

          classify(entry_summary, acc, entry)
        end
      )

    Map.put(summary, :part_count, length(entries))
  end

  defp classify(summary, acc, entry) do
    acc = %{
      acc
      | compressed_bytes: acc.compressed_bytes + entry.compressed_size,
        uncompressed_bytes: acc.uncompressed_bytes + entry.size,
        content_type_counts:
          Map.update(acc.content_type_counts, summary.content_type || "unknown", 1, &(&1 + 1))
    }

    category = category(summary)

    if category,
      do: Map.update!(acc, category, &append(&1, summary)),
      else: acc
  end

  defp append(list, summary) when length(list) < 512, do: [summary | list]
  defp append(list, _), do: list

  defp category(%{part: part, content_type: type}) do
    path = String.downcase(part)
    type = type || ""

    cond do
      String.contains?(type, "vbaProject") or String.ends_with?(path, "vbaproject.bin") ->
        :macro_parts

      String.contains?(type, "digital-signature") or String.starts_with?(path, "_xmlsignatures/") ->
        :signature_parts

      true ->
        content_category(path, type)
    end
  end

  defp content_category(path, type) do
    cond do
      String.contains?(path, "/embeddings/") ->
        :embedded_parts

      String.starts_with?(path, "customxml/") ->
        :custom_xml_parts

      String.starts_with?(type, ["image/", "audio/", "video/"]) or
          String.contains?(path, "/media/") ->
        :media_parts

      true ->
        nil
    end
  end
end
