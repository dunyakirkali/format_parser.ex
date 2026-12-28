defmodule FormatParser.Audio do
  alias __MODULE__
  alias FormatParser.Audio.{AAC, AIFF, FLAC, ID3, MP3, Ogg, WAV}

  @moduledoc """
  An Audio struct and functions.

  The Audio struct contains the fields format, sample_rate_hz, num_audio_channels, intrinsics and nature.

  ## Supported Formats

  | Format    | Sample Rate | Channels | Intrinsics |
  |-----------|:-----------:|:--------:|------------|
  | `:aiff`, `:aifc` | ✓           | ✓        | common, compression, duration, markers, comments, loops and chunks |
  | `:wav`    | ✓           | ✓        | WAVE format, duration, RIFF chunks, broadcast and cue metadata |
  | `:vorbis` | ✓           | ✓        | identification, tags, pictures, Ogg stream/page metadata |
  | `:opus`   | ✓           | ✓        | identification, channel mapping, tags, pictures, Ogg metadata |
  | `:flac`   | ✓           | ✓        | streaminfo, duration, tags, seek/cue tables and pictures |
  | `:oggflac` | ✓           | ✓        | mapped FLAC metadata, Ogg stream/page metadata |
  | `:mp3`    | ✓           | ✓        | MPEG headers, durations, VBR, ID3 and APE tags |
  | `:aac`    | ✓           | ✓        | ADTS frames, ADIF programs, duration and ID3/APE metadata |
  | `:m4a`    |             |          | |
  | `:midi`   |             |          | format, num_tracks, time_division |

  """

  @typedoc """
  A struct representing a parsed audio file.

  ## Fields

    * `:format` - The audio format as an atom (e.g., `:wav`, `:mp3`, `:flac`)
    * `:sample_rate_hz` - The sample rate in Hz (e.g., 44100, 48000), if available
    * `:num_audio_channels` - The number of audio channels (e.g., 1 for mono, 2 for stereo)
    * `:nature` - Always `:audio` for audio files
    * `:intrinsics` - A map containing format-specific metadata

  """
  @type t :: %Audio{
          format: atom() | nil,
          sample_rate_hz: number() | nil,
          num_audio_channels: integer() | nil,
          nature: :audio,
          intrinsics: map()
        }

  defstruct [
    :format,
    :sample_rate_hz,
    :num_audio_channels,
    nature: :audio,
    intrinsics: %{}
  ]

  @doc """
  Parses an audio file or result.

  - If given a tuple `{:error, file}` where `file` is a binary, attempts to parse the audio file.
  - If given a binary `file`, attempts to parse the audio file.
  - For any other input, returns the input as-is (passthrough for parser chain).

  ## Examples

      iex> {:ok, file} = File.read("priv/test.wav")
      iex> result = FormatParser.Audio.parse(file)
      iex> result.format
      :wav
      iex> result.sample_rate_hz
      48000

      iex> FormatParser.Audio.parse(%FormatParser.Image{})
      %FormatParser.Image{}

  """
  @spec parse({:error, binary()} | binary() | any()) :: any()
  def parse({:error, file}) when is_binary(file) do
    parse_audio(file)
  end

  def parse(file) when is_binary(file) do
    parse_audio(file)
  end

  def parse(result) do
    result
  end

  defp parse_audio(file) do
    case file do
      <<kind::binary-size(4), _::binary-size(4), "WAVE", _::binary>>
      when kind in ["RIFF", "RIFX", "RF64", "BW64"] ->
        WAV.parse(file)

      <<"OggS", _::binary>> ->
        Ogg.parse(file)

      <<"FORM", _::32, kind::binary-size(4), _::binary>> when kind in ["AIFF", "AIFC"] ->
        AIFF.parse(file)

      <<"fLaC", _::binary>> ->
        FLAC.parse(file)

      <<"ID3", _::binary>> ->
        parse_tagged_audio(file)

      <<0x7FF::11, _version::2, 1::2, _protection::1, _::binary>> ->
        MP3.parse(file)

      <<_::binary-size(4), "ftypM4A ", _::binary>> ->
        parse_m4a(file)

      _ ->
        parse_aac_or_midi(file)
    end
  end

  # Decode leading ID3 only once; choose the transport from the first audio header.
  defp parse_tagged_audio(file) do
    {leading, start} = ID3.leading(file)
    audio = binary_part(file, start, byte_size(file) - start)

    case audio do
      <<0xFFF::12, _version::1, 0::2, _protection::1, _::binary>> ->
        parse_tagged_aac(file, leading, start)

      <<"ADIF", _::binary>> ->
        parse_tagged_aac(file, leading, start)

      _ ->
        MP3.parse(file, leading, start)
    end
  end

  defp parse_tagged_aac(file, leading, start) do
    case AAC.parse(file, leading, start) do
      {:error, _} -> MP3.parse(file, leading, start)
      result -> result
    end
  end

  defp parse_aac_or_midi(<<0xFFF::12, _version::1, 0::2, _protection::1, _::binary>> = file),
    do: AAC.parse(file)

  defp parse_aac_or_midi(<<"ADIF", _::binary>> = file), do: AAC.parse(file)
  defp parse_aac_or_midi(<<"MThd", x::binary>>), do: parse_midi(x)
  defp parse_aac_or_midi(file), do: {:error, file}

  defp parse_m4a(<<_::binary>>) do
    %Audio{format: :m4a}
  end

  # MIDI file format
  # Header: MThd + length (4 bytes, always 6) + format (2 bytes) + num_tracks (2 bytes) + time_division (2 bytes)
  defp parse_midi(<<
         _length::big-integer-size(32),
         format::big-integer-size(16),
         num_tracks::big-integer-size(16),
         time_division::big-integer-size(16),
         _::binary
       >>) do
    intrinsics = %{
      format: format,
      num_tracks: num_tracks,
      time_division: time_division
    }

    %Audio{format: :midi, intrinsics: intrinsics}
  end

  defp parse_midi(<<_::binary>>) do
    %Audio{format: :midi}
  end
end
