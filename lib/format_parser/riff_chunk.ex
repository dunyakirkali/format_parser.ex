defmodule FormatParser.RIFFChunk do
  @moduledoc false

  @type status :: :complete | :truncated_chunk | :missing_chunk_padding
  @type extent :: {binary(), binary(), byte() | nil, status()}

  @doc "Describes a chunk with its original offset and bounded payload, before format-specific interpretation."
  @spec describe(binary(), non_neg_integer(), non_neg_integer(), binary()) ::
          {map(), binary(), byte() | nil, status()}
  def describe(id, size, offset, tail) do
    {payload, rest, padding, status} = extent(tail, size)

    {%{
       id: :binary.copy(id),
       offset: offset,
       data_offset: offset + 8,
       size: size,
       available_size: byte_size(payload),
       complete: status != :truncated_chunk,
       payload: payload
     }, rest, padding, status}
  end

  @doc "Splits a bounded payload and its optional pad byte; never allocates the declared size."
  @spec extent(binary(), non_neg_integer()) :: extent()
  def extent(tail, size) when size > byte_size(tail), do: {tail, <<>>, nil, :truncated_chunk}

  def extent(tail, size) do
    <<payload::binary-size(size), rest::binary>> = tail

    case {rem(size, 2), rest} do
      {0, _} -> {payload, rest, nil, :complete}
      {1, <<padding, remaining::binary>>} -> {payload, remaining, padding, :complete}
      {1, <<>>} -> {payload, <<>>, nil, :missing_chunk_padding}
    end
  end
end
