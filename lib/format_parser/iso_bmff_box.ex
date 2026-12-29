defmodule FormatParser.ISOBMFFBox do
  @moduledoc false

  @doc "Reads one bounded ISO BMFF box; UUID user-type or opaque payload policy is explicit."
  @spec read(binary(), non_neg_integer(), :user_type | :opaque) ::
          {:ok, map(), binary()} | {:error, :invalid_box_size | :truncated_box_header}
  def read(<<size::32, type::binary-size(4), tail::binary>> = data, offset, uuid_mode) do
    with {:ok, length, header_size, payload} <- length(size, tail, byte_size(data)),
         {:ok, uuid, header_size, payload} <- uuid(type, header_size, payload, uuid_mode),
         true <- length >= header_size and length <= byte_size(data) do
      bytes = length - header_size
      <<body::binary-size(bytes), rest::binary>> = payload

      {:ok,
       %{
         type: type,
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

  def read(_, _, _), do: {:error, :truncated_box_header}
  defp length(0, tail, total), do: {:ok, total, 8, tail}
  defp length(1, <<size::64, tail::binary>>, _), do: {:ok, size, 16, tail}
  defp length(1, _, _), do: :error
  defp length(size, tail, _), do: {:ok, size, 8, tail}

  defp uuid("uuid", size, <<uuid::binary-size(16), tail::binary>>, :user_type),
    do: {:ok, :binary.copy(uuid), size + 16, tail}

  defp uuid("uuid", _, _, :user_type), do: :error
  defp uuid(_, size, tail, _), do: {:ok, nil, size, tail}
end
