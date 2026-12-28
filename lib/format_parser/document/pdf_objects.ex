defmodule FormatParser.Document.PDFObjects do
  @moduledoc """
  Cross-reference-based PDF object resolver, with bounded generation checks,
  reference chains, object stream decoding and shared resolution budgets.
  Page content and attachment streams are never decoded by resolution.
  """
  alias FormatParser.Document.{PDFStream, PDFSyntax}
  @objects 8192
  @object_budget 64 * 1024 * 1024
  @stream_budget 32 * 1024 * 1024

  @doc "Creates a resolver restricted to the supplied cross-reference entries."
  @spec new(binary(), map(), boolean()) :: map()
  def new(file, entries, encrypted),
    do: %{
      file: file,
      entries: entries,
      objects: %{},
      streams: %{},
      remaining: @objects,
      object_budget: @object_budget,
      stream_budget: @stream_budget,
      encrypted: encrypted,
      warnings: [],
      warning_count: 0
    }

  @doc "Resolves a direct value or an indirect reference, without resolving nested members."
  @spec resolve(term(), map()) :: {term(), map()}
  def resolve(value, state), do: resolve(value, state, [], 8)

  defp resolve({:ref, _, _} = ref, state, seen, left) when left > 0 do
    if ref in seen do
      {nil, warn(state, :reference_cycle)}
    else
      case object(ref, state) do
        {%{value: {:ref, _, _} = next}, state} ->
          resolve(next, state, [ref | seen], left - 1)

        {%{value: value}, state} ->
          {value, state}

        {nil, state} ->
          {nil, state}
      end
    end
  end

  defp resolve({:ref, _, _}, state, _, _), do: {nil, warn(state, :reference_depth_limit)}
  defp resolve(value, state, _, _), do: {value, state}

  @doc "Resolves an indirect object together with its stream offset, if any."
  @spec object(term(), map()) :: {map() | nil, map()}
  def object({:ref, n, g} = ref, state) do
    case Map.fetch(state.objects, ref) do
      {:ok, value} ->
        {value, state}

      :error when state.remaining > 0 and state.object_budget > 0 ->
        state = %{
          state
          | remaining: state.remaining - 1,
            objects: Map.put(state.objects, ref, nil)
        }

        {value, state} = lookup(n, g, state)
        {value, %{state | objects: Map.put(state.objects, ref, value)}}

      :error ->
        {nil, warn(state, :object_limit)}
    end
  end

  def object(_, state), do: {nil, state}

  defp lookup(n, g, state) do
    case state.entries[n] do
      {:plain, offset, ^g} ->
        plain(n, g, offset, state)

      {:compressed, container, index} when g == 0 and not state.encrypted ->
        compressed(n, container, index, state)

      _ ->
        {nil, warn(state, {:unresolved_object, n, g})}
    end
  end

  defp plain(n, g, offset, state) do
    case PDFSyntax.indirect(state.file, offset) do
      {:ok, %{number: ^n, generation: ^g, parsed_size: size} = object}
      when size <= state.object_budget ->
        {object, charge(state, size)}

      _ ->
        {nil, warn(charge(state, 65_536), {:invalid_object_offset, n, g})}
    end
  end

  defp compressed(n, container, index, state) do
    {object_stream, state} = object_stream(container, state)

    case object_stream do
      %{data: data, first: first, offsets: offsets} ->
        compressed_value(n, index, data, first, offsets, state)

      _ ->
        {nil, state}
    end
  end

  defp compressed_value(n, index, data, first, offsets, state) do
    case Enum.at(offsets, index) do
      {^n, offset} ->
        boundary =
          case Enum.at(offsets, index + 1) do
            {_, next} -> first + next
            _ -> byte_size(data)
          end

        compressed_body(data, first + offset, boundary - first - offset, n, state)

      _ ->
        {nil, warn(state, {:invalid_object_stream_index, n})}
    end
  end

  defp compressed_body(data, offset, length, n, state)
       when length <= 1_048_576 and length <= state.object_budget do
    case PDFSyntax.value(binary_part(data, offset, length)) do
      {:ok, value, _} ->
        {%{number: n, generation: 0, value: value, stream_offset: nil}, charge(state, length)}

      _ ->
        {nil, warn(charge(state, length), {:invalid_compressed_object, n})}
    end
  end

  defp compressed_body(_, _, _, n, state), do: {nil, warn(state, {:large_compressed_object, n})}

  defp charge(state, size),
    do: %{state | object_budget: max(0, state.object_budget - max(size, 64))}

  defp object_stream(container, state) do
    case Map.fetch(state.streams, container) do
      {:ok, value} ->
        {value, state}

      :error ->
        state = %{state | streams: Map.put(state.streams, container, nil)}
        {value, state} = load_object_stream(container, state)
        {value, %{state | streams: Map.put(state.streams, container, value)}}
    end
  end

  defp load_object_stream(container, state) do
    # Object streams themselves may not be stored in an object stream.
    case state.entries[container] do
      {:plain, _, generation} ->
        {object, state} = object({:ref, container, generation}, state)
        decode_object_stream(object, state)

      _ ->
        {nil, warn(state, {:invalid_object_stream, container})}
    end
  end

  defp decode_object_stream(
         %{value: %{"Type" => {:name, "ObjStm"}, "N" => count, "First" => first}} = object,
         state
       )
       when is_integer(count) and count in 1..4096 and is_integer(first) and first >= 0 do
    {decoded, state} = stream(object, state)

    with data when is_binary(data) and first <= byte_size(data) <- decoded,
         {:ok, offsets} <-
           object_offsets(binary_part(data, 0, first), count, [], byte_size(data) - first, -1) do
      {%{data: data, first: first, offsets: offsets}, state}
    else
      _ -> {nil, warn(state, :invalid_object_stream_header)}
    end
  end

  defp decode_object_stream(_, state), do: {nil, warn(state, :invalid_object_stream)}

  defp object_offsets(_, 0, acc, _, _), do: {:ok, Enum.reverse(acc)}

  defp object_offsets(data, count, acc, available, previous) do
    with {:ok, n, rest} <- PDFSyntax.unsigned(data),
         {:ok, offset, tail} when offset < available and offset > previous <-
           PDFSyntax.unsigned(rest) do
      object_offsets(tail, count - 1, [{n, offset} | acc], available, offset)
    else
      _ -> :error
    end
  end

  @doc "Decodes a specifically requested unencrypted structural/metadata stream."
  @spec stream(map() | nil, map()) :: {binary() | nil, map()}
  def stream(%{value: dict} = object, state) when is_map(dict) and not state.encrypted do
    {length, state} = resolve(dict["Length"], state)

    if is_integer(length) and length >= 0 and length <= state.stream_budget do
      case PDFStream.decode(state.file, object, length) do
        {:ok, data} when byte_size(data) <= state.stream_budget ->
          {:binary.copy(data),
           %{state | stream_budget: state.stream_budget - max(length, byte_size(data))}}

        {:ok, _} ->
          {nil, warn(%{state | stream_budget: 0}, :stream_budget)}

        {:error, reason} ->
          cost = min(state.stream_budget, max(length, 1_048_576))
          {nil, warn(%{state | stream_budget: state.stream_budget - cost}, reason)}
      end
    else
      {nil, warn(state, :invalid_stream_length)}
    end
  end

  def stream(_, state), do: {nil, state}

  @doc "Records a bounded diagnostic without throwing away other metadata."
  @spec warn(map(), term()) :: map()
  def warn(state, warning),
    do: %{
      state
      | warning_count: state.warning_count + 1,
        warnings:
          if(state.warning_count < 128, do: [warning | state.warnings], else: state.warnings)
    }
end
