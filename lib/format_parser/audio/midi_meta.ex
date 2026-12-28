defmodule FormatParser.Audio.MIDIMeta do
  @moduledoc """
  Standard MIDI File 1.0 meta-event fields. Text bytes are preserved without
  guessing their encoding; unfamiliar and malformed records remain opaque.
  """

  @names %{
    0x00 => :sequence_number,
    0x01 => :text,
    0x02 => :copyright,
    0x03 => :track_name,
    0x04 => :instrument_name,
    0x05 => :lyrics,
    0x06 => :marker,
    0x07 => :cue_point,
    0x08 => :program_name,
    0x09 => :device_name,
    0x20 => :channel_prefix,
    0x21 => :midi_port,
    0x2F => :end_of_track,
    0x51 => :tempo,
    0x54 => :smpte_offset,
    0x58 => :time_signature,
    0x59 => :key_signature,
    0x7F => :sequencer_specific
  }

  @doc "Returns a stable name for a known meta-event code."
  @spec name(non_neg_integer()) :: atom()
  def name(type), do: Map.get(@names, type, :unknown)

  @doc "Interprets a complete standard meta payload when its length and values are valid."
  @spec decode(non_neg_integer(), binary()) :: map()
  def decode(0x00, <<number::16>>), do: %{sequence_number: number}
  def decode(0x00, <<>>), do: %{sequence_number: nil}
  def decode(type, data) when type in 1..9, do: %{text: data}
  def decode(0x20, <<channel>>) when channel < 16, do: %{channel: channel}
  def decode(0x21, <<port>>), do: %{port: port}
  def decode(0x2F, <<>>), do: %{}

  def decode(0x51, <<tempo::24>>) when tempo > 0,
    do: %{microseconds_per_quarter_note: tempo, bpm: 60_000_000 / tempo}

  def decode(0x54, <<0::1, frame_code::2, hour::5, minute, second, frame, fraction>>) do
    %{
      frame_rate_code: frame_code,
      frames_per_second: Enum.at([24, 25, 30_000 / 1001, 30], frame_code),
      drop_frame: frame_code == 2,
      hour: hour,
      minute: minute,
      second: second,
      frame: frame,
      fractional_frame: fraction
    }
  end

  def decode(0x58, <<numerator, power, clocks, notes>>) when numerator > 0 and power <= 31,
    do: %{
      numerator: numerator,
      denominator: Bitwise.bsl(1, power),
      denominator_exponent: power,
      clocks_per_metronome_click: clocks,
      notated_32nds_per_quarter_note: notes
    }

  def decode(0x59, <<accidentals::signed-8, mode>>) when accidentals in -7..7 and mode in [0, 1],
    do: %{sharps_flats: accidentals, mode: if(mode == 0, do: :major, else: :minor)}

  def decode(0x7F, data), do: %{manufacturer_id: manufacturer(data)}
  def decode(type, _) when is_map_key(@names, type), do: %{invalid: true}
  def decode(_, _), do: %{}

  @doc "Identifies one- or three-byte MIDI manufacturer IDs without interpreting vendor bytes."
  @spec manufacturer(binary()) :: binary() | nil
  def manufacturer(<<0, a, b, _::binary>>) when a < 128 and b < 128, do: <<0, a, b>>
  def manufacturer(<<id, _::binary>>) when id > 0 and id < 128, do: <<id>>
  def manufacturer(_), do: nil
end
