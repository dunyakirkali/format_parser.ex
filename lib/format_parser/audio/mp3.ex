defmodule FormatParser.Audio.MP3 do
  @moduledoc """
  Extracts MPEG Layer III file properties and ID3/APE metadata without decoding samples.
  """
  alias FormatParser.Audio
  alias FormatParser.Audio.{ID3, MP3Frames, MP3Tags}

  @doc "Parses a tagged or independently corroborated MPEG Layer III stream."
  @spec parse(binary()) :: Audio.t() | {:error, binary()}
  def parse(file) do
    {leading, start} = ID3.leading(file)
    parse(file, leading, start)
  end

  @doc "Parses a stream with already decoded leading ID3 metadata."
  @spec parse(binary(), list(), non_neg_integer()) :: Audio.t() | {:error, binary()}
  def parse(file, leading, start) do
    {trailing, stop} = MP3Tags.trailing(file)
    {end_tag, stop} = ID3.trailing(file, stop)
    tags = leading ++ if(end_tag, do: [end_tag], else: [])
    {header, frame_metadata} = audio(file, start, stop)

    if is_nil(header) and tags == [] do
      {:error, file}
    else
      %Audio{
        format: :mp3,
        sample_rate_hz: header[:sample_rate_hz],
        num_audio_channels: header[:channels],
        intrinsics:
          Map.merge(
            trailing,
            Map.merge(frame_metadata, %{
              id3v2: tags,
              tags: collect_tags(tags),
              audio_region_start: start,
              audio_region_end: stop
            })
          )
      }
    end
  end

  defp audio(file, start, stop) do
    case MP3Frames.find(file, start, stop) do
      {offset, header} ->
        {header, MP3Frames.scan(file, offset, stop, header)}

      nil ->
        {nil,
         %{
           first_frame: nil,
           duration_seconds: nil,
           warnings: [:missing_or_unverified_mpeg_frames]
         }}
    end
  end

  defp collect_tags(tags) do
    tags
    |> Enum.flat_map(fn tag ->
      Enum.flat_map(tag.tags, fn {key, values} -> Enum.map(values, &{key, &1}) end)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end
end
