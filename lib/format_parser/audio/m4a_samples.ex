defmodule FormatParser.Audio.M4ASamples do
  @moduledoc """
  Sample-table timing, size, offset, sync, composition and dependency metadata.
  """

  alias FormatParser.Audio.M4ABoxes, as: Boxes

  @directory_limit 4096
  @aggregate_limit 1_000_000

  @doc "Reads bounded sample table entries and complete sample size/timing aggregates."
  @spec parse(map() | nil) :: map()
  def parse(box) do
    %{
      timing: timing(Boxes.child(box, "stts")),
      composition_offsets: composition(Boxes.child(box, "ctts")),
      sample_sizes: sizes(Boxes.child(box, "stsz"), Boxes.child(box, "stz2")),
      sample_to_chunk: records(Boxes.child(box, "stsc"), 12, &chunk/1),
      chunk_offsets: offsets(Boxes.child(box, "co64"), Boxes.child(box, "stco")),
      sync_samples: records(Boxes.child(box, "stss"), 4, fn <<n::32>> -> n end),
      dependencies: dependencies(Boxes.child(box, "sdtp")),
      group_assignments: Enum.map(Boxes.children(box, "sbgp"), &group_assignment/1),
      group_descriptions: Enum.map(Boxes.children(box, "sgpd"), &group_description/1)
    }
  end

  defp timing(box) do
    case records(box, 8, fn <<count::32, delta::32>> ->
           %{sample_count: count, sample_delta: delta}
         end) do
      nil ->
        nil

      table ->
        duration = Enum.reduce(table.entries, 0, &(&1.sample_count * &1.sample_delta + &2))
        sample_count = Enum.reduce(table.entries, 0, &(&1.sample_count + &2))

        Map.merge(table, %{
          duration: if(table.complete, do: duration),
          sample_count: if(table.complete, do: sample_count)
        })
    end
  end

  defp composition(%{data: <<version, _::binary>>} = box) when version in [0, 1] do
    records(box, 8, fn <<count::32, offset::32>> ->
      signed = if version == 1 and offset >= 0x80000000, do: offset - 0x100000000, else: offset
      %{sample_count: count, sample_offset: signed}
    end)
  end

  defp composition(_), do: nil

  defp records(%{data: <<version, flags::24, count::32, rest::binary>>}, width, decode) do
    amount = min(count, min(@directory_limit, div(byte_size(rest), width)))

    entries =
      for <<entry::binary-size(width) <- binary_part(rest, 0, amount * width)>>,
        do: decode.(entry)

    %{
      version: version,
      flags: flags,
      declared_count: count,
      entries: entries,
      complete: amount == count,
      directory_truncated: amount < count and byte_size(rest) >= count * width
    }
  end

  defp records(_, _, _), do: nil

  defp chunk(<<first::32, samples::32, description::32>>),
    do: %{first_chunk: first, samples_per_chunk: samples, sample_description_index: description}

  defp offsets(%{} = box, _), do: records(box, 8, fn <<offset::64>> -> offset end)
  defp offsets(_, box), do: records(box, 4, fn <<offset::32>> -> offset end)

  defp sizes(%{data: <<version, flags::24, constant::32, count::32, rest::binary>>}, _) do
    base = %{version: version, flags: flags, declared_count: count, constant_size: constant}

    if constant > 0 do
      Map.merge(base, %{
        total_bytes: constant * count,
        entries: [],
        complete: true,
        directory_truncated: false
      })
    else
      Map.merge(base, size_values(rest, count, 32))
    end
  end

  defp sizes(_, %{data: <<version, flags::24, _::24, width, count::32, rest::binary>>})
       when width in [4, 8, 16] do
    Map.merge(
      %{version: version, flags: flags, declared_count: count, field_size: width},
      size_values(rest, count, width)
    )
  end

  defp sizes(_, _), do: nil

  defp size_values(rest, count, width) do
    available = min(count, div(bit_size(rest), width))
    n = min(available, @aggregate_limit)
    directory = min(n, @directory_limit)
    <<data::bitstring-size(n * width), _::bitstring>> = rest
    <<prefix::bitstring-size(directory * width), _::bitstring>> = data

    sum =
      for <<size::size(width) <- data>>, reduce: 0 do
        acc -> acc + size
      end

    %{
      entries: for(<<size::size(width) <- prefix>>, do: size),
      complete: n == count,
      directory_truncated: directory < count,
      scanned_count: n,
      total_bytes: if(n == count, do: sum)
    }
  end

  defp dependencies(%{data: <<version, flags::24, rest::binary>>}) do
    prefix = binary_part(rest, 0, min(byte_size(rest), @directory_limit))

    %{
      version: version,
      flags: flags,
      declared_count: byte_size(rest),
      entries:
        for(
          <<leading::2, depends::2, depended::2, redundancy::2 <- prefix>>,
          do: %{
            is_leading: leading,
            depends_on: depends,
            is_depended_on: depended,
            redundancy: redundancy
          }
        ),
      complete: byte_size(prefix) == byte_size(rest)
    }
  end

  defp dependencies(_), do: nil

  defp group_assignment(%{data: <<0, flags::24, type::binary-size(4), count::32, rest::binary>>}),
    do: assignment(0, flags, type, nil, count, rest)

  defp group_assignment(%{
         data: <<1, flags::24, type::binary-size(4), parameter::32, count::32, rest::binary>>
       }),
       do: assignment(1, flags, type, parameter, count, rest)

  defp group_assignment(box), do: Boxes.raw(box.data)

  defp assignment(version, flags, type, parameter, count, rest) do
    amount = min(count, min(@directory_limit, div(byte_size(rest), 8)))

    entries =
      for <<samples::32, index::32 <- binary_part(rest, 0, amount * 8)>>,
        do: %{sample_count: samples, group_description_index: index}

    %{
      version: version,
      flags: flags,
      grouping_type: :binary.copy(type),
      parameter: parameter,
      declared_count: count,
      entries: entries,
      complete: amount == count
    }
  end

  defp group_description(%{data: <<version, flags::24, type::binary-size(4), rest::binary>>}) do
    %{version: version, flags: flags, grouping_type: :binary.copy(type), details: Boxes.raw(rest)}
  end

  defp group_description(box), do: Boxes.raw(box.data)
end
