defmodule FormatParser.Video.EBML do
  @moduledoc """
  Bounded EBML structural reader for the Matroska schema. Media blocks are
  skipped, not decoded. Unknown-length Segment and Cluster are supported.
  """
  @limit 20_000
  @level_one [
    0x114D9B74,
    0x1549A966,
    0x1F43B675,
    0x1654AE6B,
    0x1C53BB6B,
    0x1941A469,
    0x1043A770,
    0x1254C367
  ]
  @masters [
    0x1A45DFA3,
    0x18538067,
    0x114D9B74,
    0x4DBB,
    0x1549A966,
    0x6924,
    0x1654AE6B,
    0xAE,
    0xE0,
    0xE1,
    0x55B0,
    0x55D0,
    0x7670,
    0x6D80,
    0x6240,
    0x5034,
    0x5035,
    0x47E7,
    0x6624,
    0x41E4,
    0x1C53BB6B,
    0xBB,
    0xB7,
    0xDB,
    0x1941A469,
    0x61A7,
    0x1043A770,
    0x45B9,
    0xB6,
    0x80,
    0x8F,
    0x1254C367,
    0x7373,
    0x63C0,
    0x67C8,
    0xE2,
    0xE3,
    0xE4,
    0xE9
  ]
  @cluster 0x1F43B675
  @segment 0x18538067

  @doc "Reads an EBML document, retaining bounded structural metadata."
  @spec read(binary()) :: %{elements: [map()], complete: boolean()}
  def read(data) do
    {elements, _, _, complete} = scan(data, 0, @limit, 0, :root, [])
    %{elements: elements, complete: complete}
  end

  defp scan(<<>>, _, budget, _, _, acc), do: {Enum.reverse(acc), <<>>, budget, true}
  defp scan(data, _, 0, _, _, acc), do: {Enum.reverse(acc), data, 0, false}

  defp scan(data, offset, budget, depth, scope, acc) do
    case header(data) do
      {:ok, id, _, _, _} when scope == :cluster and id in @level_one ->
        {Enum.reverse(acc), data, budget, true}

      {:ok, id, size, payload, header_size} ->
        {node, rest, remaining} =
          element(id, size, payload, offset + header_size, budget - 1, depth)

        node = Map.merge(node, %{id: id, offset: offset, declared_size: size})

        if node.complete do
          scan(rest, offset + byte_size(data) - byte_size(rest), remaining, depth, scope, [
            node | acc
          ])
        else
          {Enum.reverse([node | acc]), rest, remaining, false}
        end

      :error ->
        {Enum.reverse(acc), data, budget, false}
    end
  end

  defp element(id, :unknown, payload, offset, budget, depth) when id in [@segment, @cluster] do
    scope = if id == @cluster, do: :cluster, else: :segment
    {children, rest, remaining, complete} = descend(payload, offset, budget, depth, scope)
    {node(id, children, <<>>, byte_size(payload) - byte_size(rest), complete), rest, remaining}
  end

  defp element(_, :unknown, payload, _, budget, _) do
    {node(nil, [], <<>>, 0, false), payload, budget}
  end

  defp element(id, size, payload, offset, budget, depth) do
    available = min(size, byte_size(payload))
    <<body::binary-size(available), rest::binary>> = payload
    {children, data, remaining, complete} = body(id, body, offset, budget, depth)
    {node(id, children, data, available, complete and available == size), rest, remaining}
  end

  defp body(id, data, offset, budget, depth) when id in @masters do
    {children, _, remaining, complete} = descend(data, offset, budget, depth, :nested)
    {children, <<>>, remaining, complete}
  end

  # Known-sized clusters and media/attachment bytes never enter the metadata tree.
  defp body(id, _, _, budget, _) when id in [@cluster, 0xA3, 0xA0, 0xA1, 0x465C, 0xEC],
    do: {[], <<>>, budget, true}

  defp body(_, data, _, budget, _), do: {[], data, budget, true}

  defp descend(data, offset, budget, depth, scope) when depth < 16,
    do: scan(data, offset, budget, depth + 1, scope, [])

  defp descend(data, _, budget, _, _), do: {[], data, budget, false}

  defp node(id, children, data, size, complete) do
    %{id: id, children: children, data: data, size: size, complete: complete}
  end

  defp header(data) do
    with {:ok, id, rest, id_width} <- vint(data, 4, :id),
         {:ok, size, payload, size_width} <- vint(rest, 8, :size) do
      {:ok, id, size, payload, id_width + size_width}
    end
  end

  defp vint(<<first, _::binary>> = data, limit, type) when first > 0 do
    width = width(first, 1)

    if width <= limit and byte_size(data) >= width do
      <<value::unsigned-size(width * 8), rest::binary>> = data
      marker = Integer.pow(2, 7 * width)
      decoded = value - marker

      case {type, decoded} do
        {:size, n} when n == marker - 1 -> {:ok, :unknown, rest, width}
        {:id, n} when n == marker - 1 -> :error
        {:id, _} -> {:ok, value, rest, width}
        {:size, _} -> {:ok, decoded, rest, width}
      end
    else
      :error
    end
  end

  defp vint(_, _, _), do: :error
  defp width(first, n) when first >= 128, do: n
  defp width(first, n), do: width(first * 2, n + 1)
end
