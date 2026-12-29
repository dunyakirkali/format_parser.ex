defmodule FormatParser.AudioTest do
  use ExUnit.Case

  test "parse passed error" do
    {:ok, file} = File.read("priv/test.aiff")

    assert FormatParser.Audio.parse({:error, file}).format == :aiff
  end

  test "parse file" do
    {:ok, file} = File.read("priv/test.aiff")

    assert FormatParser.Audio.parse(file).format == :aiff
  end

  test "route passed result" do
    video = %FormatParser.Video{format: :mp4, width_px: 123, height_px: 456}
    assert FormatParser.Audio.parse(video) == video
  end

  test "aiff" do
    {:ok, file} = File.read("priv/test.aiff")

    assert FormatParser.parse(file).format == :aiff
    assert FormatParser.parse(file).nature == :audio
    assert FormatParser.parse(file).num_audio_channels == 2
    assert FormatParser.parse(file).sample_rate_hz == 44_100
    assert %{num_frames: 46_433, bits_per_sample: 16} = FormatParser.parse(file).intrinsics
  end

  test "wav" do
    {:ok, file} = File.read("priv/test.wav")

    assert FormatParser.parse(file).format == :wav
    assert FormatParser.parse(file).nature == :audio
    assert FormatParser.parse(file).sample_rate_hz == 48_000
    assert FormatParser.parse(file).num_audio_channels == 2

    assert %{
             byte_rate: 192_000,
             block_align: 4,
             bits_per_sample: 16
           } = FormatParser.parse(file).intrinsics
  end

  test "vorbis" do
    {:ok, file} = File.read("priv/test.ogg")

    assert FormatParser.parse(file).format == :vorbis
    assert FormatParser.parse(file).nature == :audio
    assert FormatParser.parse(file).sample_rate_hz == 44_100
    assert FormatParser.parse(file).num_audio_channels == 2

    assert %{vorbis_version: 0} = FormatParser.parse(file).intrinsics
  end

  test "flac" do
    {:ok, file} = File.read("priv/test.flac")

    assert FormatParser.parse(file).format == :flac
    assert FormatParser.parse(file).nature == :audio
    assert FormatParser.parse(file).sample_rate_hz == 96_000
    assert FormatParser.parse(file).num_audio_channels == 2
  end

  test "mp3" do
    {:ok, file} = File.read("priv/test.mp3")

    assert FormatParser.parse(file).format == :mp3
    assert FormatParser.parse(file).nature == :audio
  end

  test "aac" do
    {:ok, file} = File.read("priv/test.aac")

    assert FormatParser.parse(file).format == :aac
    assert FormatParser.parse(file).nature == :audio
  end

  test "m4a" do
    {:ok, file} = File.read("priv/test.m4a")

    assert FormatParser.parse(file).format == :m4a
    assert FormatParser.parse(file).nature == :audio
  end

  test "ogg flac" do
    {:ok, file} = File.read("priv/test.oggflac")

    assert FormatParser.parse(file).format == :oggflac
    assert FormatParser.parse(file).nature == :audio
  end

  test "opus" do
    {:ok, file} = File.read("priv/test.opus")

    assert FormatParser.parse(file).format == :opus
    assert FormatParser.parse(file).nature == :audio
    assert FormatParser.parse(file).sample_rate_hz == 48_000
    assert FormatParser.parse(file).num_audio_channels == 2

    assert %{
             version: 1,
             pre_skip: 312,
             output_gain: 0,
             mapping_family: 0
           } = FormatParser.parse(file).intrinsics
  end

  test "midi" do
    {:ok, file} = File.read("priv/test.mid")

    assert FormatParser.parse(file).format == :midi
    assert FormatParser.parse(file).nature == :audio

    assert %{format: 1, num_tracks: 1, time_division: 480, duration_seconds: 0.0, complete: true} =
             FormatParser.parse(file).intrinsics
  end
end
