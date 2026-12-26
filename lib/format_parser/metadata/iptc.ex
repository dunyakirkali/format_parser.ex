defmodule FormatParser.Metadata.IPTC do
  @moduledoc """
  Reads Photoshop Image Resource Blocks and their IPTC IIM datasets. DataSet
  values remain binary (including legacy text encodings); repeated and unknown
  resources/datasets retain their IDs and payloads.
  """
  @max_entries 4096
  @names %{
    5 => :object_name,
    7 => :edit_status,
    10 => :urgency,
    12 => :subject_reference,
    15 => :category,
    20 => :supplemental_categories,
    25 => :keywords,
    40 => :special_instructions,
    55 => :date_created,
    60 => :time_created,
    62 => :digital_creation_date,
    63 => :digital_creation_time,
    80 => :byline,
    85 => :byline_title,
    90 => :city,
    92 => :sublocation,
    95 => :province_state,
    100 => :country_code,
    101 => :country_name,
    103 => :original_transmission_reference,
    105 => :headline,
    110 => :credit,
    115 => :source,
    116 => :copyright_notice,
    118 => :contact,
    120 => :caption,
    122 => :writer_editor
  }

  @doc "Parses a sequence of Photoshop 8BIM resource blocks."
  @spec resources(binary()) :: map()
  def resources(data), do: read_resources(data, [], 0)

  defp read_resources(<<>>, acc, _), do: %{resources: Enum.reverse(acc), warnings: []}

  defp read_resources(_, acc, count) when count >= @max_entries,
    do: %{resources: Enum.reverse(acc), warnings: [:resource_limit_reached]}

  defp read_resources(<<"8BIM", id::16, name_size, rest::binary>>, acc, count) do
    name_pad = rem(name_size + 1, 2)

    with <<name::binary-size(name_size), _::binary-size(name_pad), size::32, tail::binary>> <-
           rest,
         data_pad = rem(size, 2),
         <<value::binary-size(size), _::binary-size(data_pad), remaining::binary>> <- tail do
      resource = %{id: id, name: :binary.copy(name), data: :binary.copy(value)}
      resource = if id == 0x0404, do: Map.put(resource, :iptc, datasets(value)), else: resource
      read_resources(remaining, [resource | acc], count + 1)
    else
      _ -> %{resources: Enum.reverse(acc), warnings: [:truncated_resource]}
    end
  end

  defp read_resources(_, acc, _),
    do: %{resources: Enum.reverse(acc), warnings: [:invalid_resource_signature]}

  @doc "Decodes the envelope of IPTC IIM datasets, with standard and extended lengths."
  @spec datasets(binary()) :: map()
  def datasets(data), do: read_datasets(data, [], 0, :strict)

  @doc "Reads IIM datasets allowing up to three zero padding bytes for TIFF LONGs."
  @spec datasets(binary(), :word_padded) :: map()
  def datasets(data, :word_padded), do: read_datasets(data, [], 0, :word_padded)
  defp read_datasets(<<>>, acc, _, _), do: %{datasets: Enum.reverse(acc), warnings: []}

  defp read_datasets(data, acc, _, :word_padded) when data in [<<0>>, <<0, 0>>, <<0, 0, 0>>],
    do: %{datasets: Enum.reverse(acc), warnings: []}

  defp read_datasets(_, acc, count, _) when count >= @max_entries,
    do: %{datasets: Enum.reverse(acc), warnings: [:dataset_limit_reached]}

  defp read_datasets(
         <<0x1C, record, dataset, extended::1, len::15, rest::binary>>,
         acc,
         count,
         padding
       ) do
    with {:ok, size, remaining} <- length_field(extended, len, rest),
         <<data::binary-size(size), tail::binary>> <- remaining do
      entry = %{
        record: record,
        dataset: dataset,
        name: name(record, dataset),
        data: :binary.copy(data)
      }

      read_datasets(tail, [entry | acc], count + 1, padding)
    else
      _ -> %{datasets: Enum.reverse(acc), warnings: [:truncated_dataset]}
    end
  end

  defp read_datasets(_, acc, _, _),
    do: %{datasets: Enum.reverse(acc), warnings: [:invalid_dataset_marker]}

  defp length_field(0, length, rest), do: {:ok, length, rest}

  defp length_field(1, count, rest) when count in 1..4 do
    case rest do
      <<bytes::binary-size(count), remaining::binary>> ->
        {:ok, :binary.decode_unsigned(bytes), remaining}

      _ ->
        :error
    end
  end

  defp length_field(_, _, _), do: :error
  defp name(1, 90), do: :coded_character_set
  defp name(2, tag), do: Map.get(@names, tag)
  defp name(_, _), do: nil
end
