defmodule FormatParser.Image.HEIFBoxes do
  @moduledoc false
  alias FormatParser.ISOBMFFBox

  @max_boxes 10_000
  @max_depth 10
  @containers ~w(iprp ipco dinf grpl moov trak mdia minf stbl edts tref)
  @visual_entries ~w(av01 hvc1 hev1 avc1 avc3 jpeg uncv)

  @doc "Reads an ISO BMFF box tree while bounding lengths, count and depth."
  @spec parse(binary()) :: {[map()], [term()]}
  def parse(file) do
    {boxes, state} = scan(file, 0, 0, %{left: @max_boxes, warnings: []}, [])
    {boxes, Enum.reverse(state.warnings)}
  end

  @doc "Returns the direct children of the requested type."
  @spec children(map(), binary()) :: [map()]
  def children(box, type), do: Enum.filter(box.children, &(&1.type == type))

  @doc "Returns the first direct child of the requested type."
  @spec child(map(), binary()) :: map() | nil
  def child(box, type), do: Enum.find(box.children, &(&1.type == type))

  @doc "Removes internal payload bytes from a box tree."
  @spec inventory([map()]) :: [map()]
  def inventory(boxes) do
    Enum.map(boxes, fn box ->
      box |> Map.delete(:data) |> Map.update!(:children, &inventory/1)
    end)
  end

  defp scan(<<>>, _, _, state, acc), do: {Enum.reverse(acc), state}

  defp scan(_, offset, depth, state, acc) when depth > @max_depth,
    do: {Enum.reverse(acc), warn(state, {:box_depth_limit, offset})}

  defp scan(_, offset, _, %{left: 0} = state, acc),
    do: {Enum.reverse(acc), warn(state, {:box_count_limit, offset})}

  defp scan(data, offset, depth, state, acc) do
    case ISOBMFFBox.read(data, offset, :user_type) do
      {:ok, box, remaining} ->
        state = %{state | left: state.left - 1}
        {children, state} = descend(box, depth, state)

        scan(remaining, offset + box.size, depth, state, [Map.put(box, :children, children) | acc])

      {:error, reason} ->
        {Enum.reverse(acc), warn(state, {reason, offset})}
    end
  end

  defp descend(box, depth, state) do
    case child_offset(box) do
      nil ->
        {[], state}

      offset when offset <= box.data_length ->
        <<_::binary-size(offset), children::binary>> = box.data
        scan(children, box.data_offset + offset, depth + 1, state, [])

      _ ->
        {[], warn(state, {:truncated_container_header, box.offset})}
    end
  end

  defp child_offset(%{type: type}) when type in @containers, do: 0
  defp child_offset(%{type: type}) when type in ["meta", "iref"], do: 4
  defp child_offset(%{type: "iinf", data: <<0, _::binary>>}), do: 6
  defp child_offset(%{type: "iinf"}), do: 8
  defp child_offset(%{type: type}) when type in ["stsd", "dref"], do: 8
  defp child_offset(%{type: type}) when type in @visual_entries, do: 78
  defp child_offset(_), do: nil

  defp warn(state, warning), do: %{state | warnings: [warning | state.warnings]}
end
