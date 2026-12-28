defmodule FormatParser.Audio.M4ABoxes do
  @moduledoc """
  Bounded ISO Base Media File Format box reader for audio/video movies and metadata.
  """

  @max_boxes 10_000
  @max_depth 12
  @containers ~w(moov trak mdia minf stbl edts dinf udta ilst tref mvex moof traf mfra wave sinf schi)
  @audio_entries ~w(mp4a alac enca ac-3 ec-3 Opus fLaC dfLa samr sawb sowt twos lpcm in24 in32 fl32 fl64 ulaw alaw .mp3 mp3a)

  @visual_entries ~w(avc1 avc2 avc3 avc4 hvc1 hev1 dvh1 dvhe dvav dva1 av01 vp08 vp09 mp4v mp2v jpeg mjpa mjpb apch apcn apcs apco ap4h ap4x encv vvc1 vvi1 s263 2vuy v210 v216 r210 yuv2 cvid h263)
  @visual_entries @visual_entries ++ ["raw ", "png ", "tiff", "rle "]

  @doc "Reads valid file-type brand metadata from an ftyp box."
  @spec brands(map() | nil) :: map() | nil
  def brands(%{type: "ftyp", data: <<major::binary-size(4), minor::32, rest::binary>>})
      when rem(byte_size(rest), 4) == 0 and byte_size(rest) <= 65_536 do
    %{
      major_brand: :binary.copy(major),
      minor_version: minor,
      compatible_brands: for(<<brand::binary-size(4) <- rest>>, do: :binary.copy(brand))
    }
  end

  def brands(_), do: nil

  @doc "Reads a bounded box tree with original offsets and warnings."
  @spec parse(binary()) :: {[map()], [term()]}
  def parse(file) do
    {boxes, state} = scan(file, 0, nil, 0, %{left: @max_boxes, warnings: []}, [])
    {boxes, Enum.reverse(state.warnings)}
  end

  @doc "Finds the first child of the given type, including on an absent parent."
  @spec child(map() | nil, binary()) :: map() | nil
  def child(box, type), do: List.first(children(box, type))

  @doc "Lists direct children with the given four-byte box type."
  @spec children(map() | nil, binary()) :: [map()]
  def children(nil, _), do: []
  def children(box, type), do: Enum.filter(box.children, &(&1.type == type))

  @doc "Returns every descendant of the given type, in file order."
  @spec descendants([map()], binary()) :: [map()]
  def descendants(boxes, type) do
    Enum.flat_map(boxes, fn box ->
      own = if box.type == type, do: [box], else: []
      own ++ descendants(box.children, type)
    end)
  end

  @doc "Returns box payload or an empty binary."
  @spec data(map() | nil) :: binary()
  def data(nil), do: <<>>
  def data(box), do: box.data

  @doc "Returns a metadata-only inventory; no media payload is retained."
  @spec inventory([map()]) :: [map()]
  def inventory(boxes) do
    Enum.map(boxes, fn box ->
      box |> Map.delete(:data) |> Map.update!(:children, &inventory/1)
    end)
  end

  @doc "Copies a bounded raw prefix of an otherwise uninterpreted payload."
  @spec raw(binary()) :: map()
  def raw(data) do
    available = min(byte_size(data), 4096)

    %{
      size: byte_size(data),
      prefix: :binary.copy(binary_part(data, 0, available)),
      truncated: available < byte_size(data)
    }
  end

  defp scan(<<>>, _, _, _, state, acc), do: {Enum.reverse(acc), state}

  defp scan(<<0::32>>, _, parent, _, state, acc) when parent in @visual_entries,
    do: {Enum.reverse(acc), state}

  defp scan(_, offset, _, depth, state, acc) when depth > @max_depth,
    do: {Enum.reverse(acc), warn(state, {:box_depth_limit, offset})}

  defp scan(_, offset, _, _, %{left: 0} = state, acc),
    do: {Enum.reverse(acc), warn(state, {:box_count_limit, offset})}

  defp scan(data, offset, parent, depth, state, acc) do
    case box(data, offset) do
      {:ok, box, remaining} ->
        state = %{state | left: state.left - 1}
        {children, state} = descend(box, parent, depth, state)

        scan(remaining, offset + box.size, parent, depth, state, [
          Map.put(box, :children, children) | acc
        ])

      {:error, reason} ->
        {Enum.reverse(acc), warn(state, {reason, offset})}
    end
  end

  defp box(<<size::32, type::binary-size(4), tail::binary>> = data, offset) do
    with {:ok, length, header_size, payload} <- length(size, tail, byte_size(data)),
         {:ok, uuid, header_size, payload} <- uuid(type, header_size, payload),
         true <- length >= header_size and length <= byte_size(data) do
      bytes = length - header_size
      <<body::binary-size(bytes), rest::binary>> = payload

      {:ok,
       %{
         type: :binary.copy(type),
         size: length,
         size_field: size,
         offset: offset,
         header_size: header_size,
         data_offset: offset + header_size,
         data_length: bytes,
         uuid: uuid,
         data: body
       }, rest}
    else
      _ -> {:error, :invalid_box_size}
    end
  end

  defp box(_, _), do: {:error, :truncated_box_header}
  defp length(0, tail, total), do: {:ok, total, 8, tail}
  defp length(1, <<size::64, tail::binary>>, _), do: {:ok, size, 16, tail}
  defp length(1, _, _), do: :error
  defp length(size, tail, _), do: {:ok, size, 8, tail}

  defp uuid("uuid", size, <<uuid::binary-size(16), tail::binary>>),
    do: {:ok, :binary.copy(uuid), size + 16, tail}

  defp uuid("uuid", _, _), do: :error
  defp uuid(_, size, tail), do: {:ok, nil, size, tail}

  defp descend(box, parent, depth, state) do
    case child_offset(box, parent) do
      nil ->
        {[], state}

      offset when offset <= box.data_length ->
        <<_::binary-size(offset), children::binary>> = box.data
        scan(children, box.data_offset + offset, box.type, depth + 1, state, [])

      _ ->
        {[], warn(state, {:truncated_container_header, box.offset})}
    end
  end

  defp child_offset(_, "ilst"), do: 0
  defp child_offset(%{type: type}, _) when type in @containers, do: 0

  defp child_offset(%{type: "meta", data: <<size::32, type::binary-size(4), _::binary>>}, _)
       when size >= 8 and type in ["hdlr", "keys", "ilst"], do: 0

  defp child_offset(%{type: "meta"}, _), do: 4
  defp child_offset(%{type: type}, _) when type in ["stsd", "dref"], do: 8

  defp child_offset(%{type: type, data: <<_::64, version::16, _::binary>>}, "stsd")
       when type in @audio_entries do
    %{0 => 28, 1 => 44, 2 => 64}[version]
  end

  defp child_offset(
         %{type: type, data: <<_::binary-size(76), table::signed-16, _::binary>>},
         "stsd"
       )
       when type in @visual_entries do
    # An inline QuickTime color table is not a sequence of child atoms.
    if table != 0, do: 78
  end

  defp child_offset(_, _), do: nil
  defp warn(state, warning), do: %{state | warnings: [warning | state.warnings]}
end
