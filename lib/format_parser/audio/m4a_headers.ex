defmodule FormatParser.Audio.M4AHeaders do
  @moduledoc """
  Movie, media and track headers, including QuickTime timestamps and edit lists.
  """
  import Bitwise
  alias FormatParser.Audio.M4ABoxes, as: Boxes

  @epoch 2_082_844_800
  @max_entries 4096

  @doc "Reads an mvhd or mdhd version 0 or 1 header."
  @spec timing(map() | nil) :: map() | nil
  def timing(%{
        type: type,
        data: <<0, flags::24, created::32, modified::32, scale::32, duration::32, rest::binary>>
      }),
      do: timing_values(type, 0, flags, created, modified, scale, duration, rest)

  def timing(%{
        type: type,
        data: <<1, flags::24, created::64, modified::64, scale::32, duration::64, rest::binary>>
      }),
      do: timing_values(type, 1, flags, created, modified, scale, duration, rest)

  def timing(_), do: nil

  defp timing_values(type, version, flags, created, modified, scale, duration, rest) do
    base = %{
      version: version,
      flags: flags,
      creation_time_raw: created,
      modification_time_raw: modified,
      creation_time: timestamp(created),
      modification_time: timestamp(modified),
      timescale: scale,
      duration: duration,
      duration_seconds: seconds(duration, scale)
    }

    Map.merge(base, extra(type, rest))
  end

  defp extra("mdhd", <<language::16, quality::16, _::binary>>),
    do: %{language: language(language), language_raw: language, quality: quality}

  defp extra(
         "mvhd",
         <<rate::signed-32, volume::signed-16, _::80, matrix::binary-size(36), _::192, next::32,
           _::binary>>
       ) do
    %{
      rate: rate / 65_536,
      volume: volume / 256,
      matrix: for(<<n::signed-32 <- matrix>>, do: n),
      next_track_id: next
    }
  end

  defp extra(_, _), do: %{}

  @doc "Converts a duration measured in a positive timescale; all-ones is unknown."
  @spec seconds(integer() | nil, integer() | nil) :: float() | nil
  def seconds(n, scale)
      when is_integer(n) and n >= 0 and n not in [0xFFFFFFFF, 0xFFFFFFFFFFFFFFFF] and
             is_integer(scale) and scale > 0,
      do: n / scale

  def seconds(_, _), do: nil

  @doc "Decodes a packed ISO 639-2/T language code without guessing legacy codes."
  @spec language(non_neg_integer()) :: binary() | nil
  def language(value) do
    <<_::1, a::5, b::5, c::5>> = <<value::16>>
    if a in 1..26 and b in 1..26 and c in 1..26, do: <<a + 96, b + 96, c + 96>>
  end

  defp timestamp(0), do: nil

  defp timestamp(value) do
    case DateTime.from_unix(value - @epoch) do
      {:ok, time} -> DateTime.to_iso8601(time)
      _ -> nil
    end
  end

  @doc "Reads tkhd fields, including enablement, presentation duration and volume."
  @spec track(map() | nil) :: map() | nil
  def track(%{
        data:
          <<0, flags::24, created::32, modified::32, id::32, _::32, duration::32, rest::binary>>
      }),
      do: track_values(0, flags, created, modified, id, duration, rest)

  def track(%{
        data:
          <<1, flags::24, created::64, modified::64, id::32, _::32, duration::64, rest::binary>>
      }),
      do: track_values(1, flags, created, modified, id, duration, rest)

  def track(_), do: nil

  defp track_values(
         version,
         flags,
         created,
         modified,
         id,
         duration,
         <<_::64, layer::signed-16, alternate::16, volume::signed-16, _::16,
           matrix::binary-size(36), width::32, height::32, _::binary>>
       ) do
    %{
      version: version,
      flags: flags,
      enabled: band(flags, 1) != 0,
      in_movie: band(flags, 2) != 0,
      in_preview: band(flags, 4) != 0,
      creation_time_raw: created,
      modification_time_raw: modified,
      creation_time: timestamp(created),
      modification_time: timestamp(modified),
      track_id: id,
      duration: duration,
      layer: layer,
      alternate_group: alternate,
      volume: volume / 256,
      matrix: for(<<n::signed-32 <- matrix>>, do: n),
      width: width / 65_536,
      height: height / 65_536
    }
  end

  defp track_values(_, _, _, _, _, _, _), do: nil

  @doc "Extracts the media handler and its name."
  @spec handler(map() | nil) :: map() | nil
  def handler(%{
        data:
          <<version, flags::24, component::binary-size(4), type::binary-size(4), _::96,
            name::binary>>
      }) do
    %{
      version: version,
      flags: flags,
      component: :binary.copy(component),
      type: :binary.copy(type),
      name:
        name
        |> binary_part(0, min(byte_size(name), 4096))
        |> :binary.split(<<0>>)
        |> hd()
        |> :binary.copy()
    }
  end

  def handler(_), do: nil

  @doc "Reads an edit list, preserving signed media time and media rate."
  @spec edits(map() | nil, integer() | nil) :: map() | nil
  def edits(%{data: <<version, flags::24, count::32, rest::binary>>}, scale)
      when version in [0, 1] do
    width = if version == 0, do: 32, else: 64
    bytes = div(width * 2 + 32, 8)
    amount = min(count, min(@max_entries, div(byte_size(rest), bytes)))
    prefix = binary_part(rest, 0, amount * bytes)

    entries =
      for <<duration::size(width), time::signed-size(width), integer::signed-16,
            fraction::16 <- prefix>>,
          do: %{
            segment_duration: duration,
            media_time: time,
            media_rate: integer + fraction / 65_536
          }

    %{
      version: version,
      flags: flags,
      declared_count: count,
      complete: amount == count,
      entries: entries,
      duration_seconds:
        if(amount == count,
          do: seconds(Enum.sum(Enum.map(entries, & &1.segment_duration)), scale)
        )
    }
  end

  def edits(_, _), do: nil

  @doc "Reads the sound media header's signed 8.8 balance."
  @spec sound(map() | nil) :: map() | nil
  def sound(%{data: <<version, flags::24, balance::signed-16, _::16, _::binary>>}),
    do: %{version: version, flags: flags, balance: balance / 256}

  def sound(_), do: nil

  @doc "Retains referenced track IDs, never opening external data references."
  @spec references(map() | nil) :: [map()]
  def references(nil), do: []

  def references(box) do
    Enum.map(box.children, fn entry ->
      data = Boxes.data(entry)
      size = min(div(byte_size(data), 4), @max_entries) * 4

      %{
        type: entry.type,
        track_ids: for(<<id::32 <- binary_part(data, 0, size)>>, do: id),
        complete: byte_size(data) == size
      }
    end)
  end
end
