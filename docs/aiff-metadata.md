# AIFF and AIFF-C metadata

The parser handles FORM AIFF and FORM AIFC using big-endian IFF chunk
headers and even-byte alignment. It is dependency-free and does not
decode, retain or copy sound data. The public format atoms are `:aiff`
and `:aifc`, respectively.

```elixir
result = FormatParser.parse(File.read!("priv/test.aiff"))
result.format                          # :aiff
result.sample_rate_hz                  # 44100
result.num_audio_channels              # 2
result.intrinsics.num_frames           # 46433
result.intrinsics.sample_count         # 46433
result.intrinsics.bits_per_sample      # 16
result.intrinsics.duration_seconds     # 1.0529024943310659
result.intrinsics.chunks
```

## Standard chunks and common extensions

| Chunk | Information extracted |
| --- | --- |
| COMM | Channels, raw frame count, bit depth, 80-bit extended sample-rate components and finite numeric rate, compression FourCC/name and recognized codec, Microsoft ACM tag when applicable. |
| SSND | Alignment offset, block size, absolute start of sample bytes, declared/available data length and completeness. |
| FVER | Raw 1904-epoch version timestamp, ISO date, version-1 marker. |
| MARK | Ordered marker IDs, sample-frame positions and Pascal names. |
| INST | Base note, signed detune, note and velocity ranges, gain, sustain/release mode and marker references. |
| COMT | Ordered comment timestamps (1904 epoch), optional marker IDs, text and raw bytes. |
| NAME, AUTH, (c), ANNO | Name, author, copyright and annotations, preserving duplicates and bytes. |
| SAXL | Ordered marker-linked sound accelerator records and bounded codec-state bytes. |
| AESD | Stored 24-byte AES channel status data and length check. |
| APPL | Application signature, optional pdos/stoc Pascal application name and bounded application bytes. |
| MIDI | Bounded MIDI payload (not decoded or executed). |
| PEAK | Version, stored timestamp, ordered amplitude/sample position pairs, raw float bits. |
| CHAN | Core Audio layout tag, channel bitmap, channel labels/flags/coordinates and raw coordinate bits. |
| ID3 | Embedded ID3v2 metadata, including common typed frames from the [MP3 metadata parser](mp3-metadata.md). Offsets are relative to the chunk data, not physical file offsets. |
| Other | Ordered chunk identifier and bounded raw payload. |

Each entry in `intrinsics.chunks` contains numeric byte offsets at the
chunk header and payload, ID, declared size, available size, physical
completeness and decoded value. The FORM size bounds the scan; trailing
data outside the FORM is not interpreted. Chunks need not appear in a
particular order. Unknown/repeated chunks are retained, and duplicate
standard singleton chunks, missing required data and malformed/truncated
structures are flagged. The metadata after SSND is still inspected.

## Timing and compression

AIFF and AIFC `COMM` describe the stream's sample properties. The rate
is an 80-bit extended float, not an ordinary IEEE-754 64-bit float; the
parser retains the sign, exponent and mantissa. Ordinary integer rates
remain integers, finite fractional rates are floats, and unrepresentable
or invalid rates have no duration.

The raw `num_frames` is never overwritten. `sample_count` represents
decoded interchannel sample frames for known sample-based codecs and
fixed packet conventions. AIFF PCM, AIFC PCM (including sowt), float,
A-law and mu-law use one decoded frame per COMM count. Common AIFC IMA4,
MACE3/MACE6, GSM and QCELP packet conventions use 64, 6, 160 and 160
decoded sample frames respectively. `duration_source` distinguishes a
direct count from packet-based conversion. Unknown/other compressed
codecs retain the FourCC and raw count but no inferred duration.

For example, the independent IMA4 fixture has COMM count 35, decoded
sample count 2240 and duration 0.101587 seconds at 22050 Hz. The
calculation agrees with ffprobe. For complete sound chunks,
`average_bitrate_bps` uses the observed sound bytes divided by
the declared duration; padding outside the sample data is excluded.
No codec frame or audio integrity validation is performed.

## Safety and limitations

- The parser scans at most 4096 chunks; decodes at most 4096 records per
  structured chunk and 16384 total. Metadata decoding has an 8 MiB
  aggregate byte budget. Structured chunks larger than 1 MiB are not
  decoded (the directory still records them).
- Unknown/application/MIDI/AESD data retain at most 64 KiB with declared
  length and completeness. Audio samples are never stored. Truncated
  SSND headers retain only available size/offset properties.
- Typical text is ASCII/UTF-8; invalid UTF-8 bytes use a Latin-1 fallback,
  not an asserted MacRoman encoding. Text payloads retain original bytes
  when included. Non-finite numeric peak and coordinate values retain
  their raw bits rather than invalid floats.
- Compression codec-specific state, proprietary Apple Loops and
  application data, AES channel-status bitfield interpretation, MIDI
  event decoding and audio compression/decompression are outside scope.
  ID3 links are not fetched. Unknown codec durations are not guessed.

## References

- [Apple AIFF 1.3 and AIFF-C specifications (archived original documents)](https://mmsp.ece.mcgill.ca/Documents/AudioFormats/AIFF/AIFF.html)
- [Apple AIFF-C file type note](https://gswv.apple2.org.za/a2zine/GS.WorldView/Resources/APPLE.SOUND.FILES/AIFF-C.html)
- [Apple Sound Manager reference](https://developer.apple.com/library/archive/documentation/mac/pdf/Sound/Sound_Manager.pdf)
- [FFmpeg AIFF demuxer reference (packet duration, codec and layout conventions)](https://ffmpeg.org/doxygen/trunk/aiffdec_8c_source.html)
