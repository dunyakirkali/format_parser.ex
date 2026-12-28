defmodule FormatParser.Video.AVIChunks do
  @moduledoc """
  Bounded RIFF/AVI and OpenDML AVIX chunk walker. Media payloads are skipped,
  including nested rec lists; indexes inside movi are retained.
  """
  @metadata_limit 8192
  @media_limit 100_000
  @lists ["hdrl", "strl", "odml", "INFO", "movi", "rec "]

  @doc "Reads successive RIFF AVI/AVIX segments and their metadata directories."
  @spec read(binary()) :: %{
          segments: [map()],
          complete: boolean(),
          trailing_bytes: non_neg_integer()
        }
  def read(data) do
    {segments, tail, complete} = segments(data, 0, {@metadata_limit, @media_limit}, [])
    %{segments: segments, complete: complete, trailing_bytes: byte_size(tail)}
  end

  defp segments(<<>>, _, _, acc), do: {Enum.reverse(acc), <<>>, acc != []}
  defp segments(data, _, {0, _}, acc), do: {Enum.reverse(acc), data, false}

  defp segments(
         <<"RIFF", size::little-32, type::binary-size(4), _::binary>> = data,
         offset,
         budget,
         acc
       )
       when type in ["AVI ", "AVIX"] and size >= 4 do
    {node, rest, remaining} = chunk(data, offset, budget, 0, :metadata)

    {nodes, tail, complete} =
      segments(rest, offset + byte_size(data) - byte_size(rest), remaining, [node | acc])

    {nodes, tail, node.complete and complete}
  end

  defp segments(data, _, _, acc), do: {Enum.reverse(acc), data, false}

  defp scan(<<>>, _, budget, _, _, acc, complete), do: {Enum.reverse(acc), budget, complete}
  defp scan(_, _, {0, _} = budget, _, :metadata, acc, _), do: {Enum.reverse(acc), budget, false}
  defp scan(_, _, {_, 0} = budget, _, :media, acc, _), do: {Enum.reverse(acc), budget, false}

  defp scan(<<_::64, _::binary>> = data, offset, budget, depth, scope, acc, complete) do
    {node, rest, remaining} = chunk(data, offset, budget, depth, scope)
    {acc, remaining, retained} = retain(node, scope, acc, remaining)

    # A bad nested list does not prevent reading a sibling at a known boundary.
    scan(
      rest,
      offset + byte_size(data) - byte_size(rest),
      remaining,
      depth,
      scope,
      acc,
      node.complete and complete and retained
    )
  end

  defp scan(_, _, budget, _, _, acc, _), do: {Enum.reverse(acc), budget, false}

  defp retain(node, :metadata, acc, budget), do: {[node | acc], budget, true}

  defp retain(%{id: <<a, b, "ix">>} = node, :media, acc, budget) when a in ?0..?9 and b in ?0..?9,
    do: retain_index(node, acc, budget)

  defp retain(%{id: <<"ix", _::16>>} = node, :media, acc, budget),
    do: retain_index(node, acc, budget)

  defp retain(%{id: id} = node, :media, acc, budget) when id in ["idx1", "indx"],
    do: retain_index(node, acc, budget)

  defp retain(%{type: "rec ", children: children}, :media, acc, budget),
    do: {Enum.reverse(children, acc), budget, true}

  defp retain(_, :media, acc, budget), do: {acc, budget, true}

  defp retain_index(_, acc, {0, m}), do: {acc, {0, m}, false}
  defp retain_index(node, acc, {n, m}), do: {[node | acc], {n - 1, m}, true}

  defp chunk(<<id::binary-size(4), size::little-32, tail::binary>>, offset, budget, depth, scope) do
    amount = min(size, byte_size(tail))
    <<payload::binary-size(^amount), _::binary>> = tail
    padded = size + rem(size, 2)
    consumed = min(padded, byte_size(tail))
    rest = binary_part(tail, consumed, byte_size(tail) - consumed)
    budget = consume(budget, scope)

    {type, children, retained, remaining, complete} =
      body(id, payload, offset + 8, budget, depth, scope)

    node = %{
      id: :binary.copy(id),
      type: type,
      offset: offset,
      data_offset: offset + 8,
      size: size,
      available_size: amount,
      complete: complete and padded <= byte_size(tail),
      payload: retained,
      children: children
    }

    {node, rest, remaining}
  end

  defp consume({n, m}, :metadata), do: {n - 1, m}
  defp consume({n, m}, :media), do: {n, m - 1}

  defp body(id, <<type::binary-size(4), data::binary>>, offset, budget, depth, _)
       when id == "RIFF" and type in ["AVI ", "AVIX"] do
    descend(type, data, offset, budget, depth, :metadata)
  end

  defp body("LIST", <<type::binary-size(4), data::binary>>, offset, budget, depth, scope)
       when type in @lists do
    scope = if type in ["movi", "rec "], do: :media, else: scope
    descend(type, data, offset, budget, depth, scope)
  end

  defp body("LIST", <<type::binary-size(4), _::binary>>, _, budget, _, _),
    do: {:binary.copy(type), [], <<>>, budget, true}

  defp body(id, _, _, budget, _, _) when id in ["RIFF", "LIST"],
    do: {nil, [], <<>>, budget, false}

  defp body(id, payload, _, budget, _, :media) when id in ["idx1", "indx"],
    do: {nil, [], payload, budget, true}

  defp body(<<a, b, "ix">>, payload, _, budget, _, :media) when a in ?0..?9 and b in ?0..?9,
    do: {nil, [], payload, budget, true}

  defp body(<<"ix", _::16>>, payload, _, budget, _, :media),
    do: {nil, [], payload, budget, true}

  defp body(_, _, _, budget, _, :media), do: {nil, [], <<>>, budget, true}

  defp body(_, payload, _, budget, _, _), do: {nil, [], payload, budget, true}

  defp descend(type, data, offset, budget, depth, scope) when depth < 12 do
    {children, remaining, complete} = scan(data, offset + 4, budget, depth + 1, scope, [], true)
    {:binary.copy(type), children, <<>>, remaining, complete}
  end

  defp descend(type, _, _, budget, _, _), do: {:binary.copy(type), [], <<>>, budget, false}
end
