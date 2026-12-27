# Ogg audio metadata

The Ogg parser recognizes Vorbis, Opus and mapped FLAC streams using their identification packets, not fixed file offsets. It follows the [Ogg encapsulation format](https://www.rfc-editor.org/rfc/rfc3533.html), including lacing, zero-length packet terminators, continuation pages, stream serial numbers, and interleaving. No runtime dependencies or audio decoding are required.

```elixir
result = FormatParser.parse(File.read!("priv/test.opus"))
result.format                            # :opus
result.sample_rate_hz                    # 48000
result.intrinsics.input_sample_rate_hz   # 48000 (original-rate hint)
result.intrinsics.pre_skip               # 312
result.intrinsics.duration_seconds       # 105.77295833333334
result.intrinsics.tags["ENCODER"]
result.intrinsics.ogg.streams
```

## Codec metadata

| Format | Extracted metadata |
| --- | --- |
| Vorbis | Version, channels, sample rate, signed maximum/nominal/minimum bitrate hints, short and long block sizes, identification and comment framing bits, vendor, ordered comments, picture tags, setup-packet size. |
| Opus | Version, channels, pre-skip, original input-rate hint, signed Q8 output gain and dB, stream/coupled counts, channel mapping (families 0, 1, 2 and 255), family-3 signed Q15 column-major Ambisonic demixing coefficients and dimensions, mapping extensions, comments, optional trailing comment data and pictures. Unknown mapping families retain their extension bytes without interpreting them. |
| Ogg FLAC | Mapping version, announced non-audio header count, reconstructed native [FLAC metadata](flac-metadata.md), including STREAMINFO, comments, seek/cue tables, embedded pictures, application/reserved records and padding. |

For Vorbis and Opus, original text spelling, duplicate tags and order remain
in `comments.fields`; `tags` groups valid names in uppercase with lists
of values. Names such as ReplayGain, R128, MusicBrainz and custom keys are
not discarded. The `pictures` list decodes the base64
`METADATA_BLOCK_PICTURE` metadata header, not its image contents; linked
URIs are never fetched. Offsets in a decoded picture tag are relative to
the decoded picture block. FLAC metadata offsets are relative to the
reconstructed native metadata, marked by
`metadata_offset_space: :reconstructed_flac`; they are not physical Ogg
file offsets.

Opus sample rate is always the 48 kHz granule clock, unlike the old parser
which reported the input rate hint. The latter is separately available
as `input_sample_rate_hz`; zero is unknown (`nil`). Output gain is signed
Q8, and `output_gain_db` divides by 256. Vorbis bitrate fields retain the
signed encoded hints, including nonpositive values that indicate unspecified
rates. Codec setup codebooks, audio frames and samples are not decoded.

## Container metadata

`intrinsics.ogg` contains the first recognized audio stream's serial,
the physical page count, bounded page directory, ordered logical streams,
file size and parsed bytes, completeness and warnings. Each retained page
exposes absolute byte offset/size, payload size, stream serial, sequence,
stored checksum, raw header flags, continuation/BOS/EOS flags, granule
position (negative/sentinel means unknown), lacing table and ending packet
count.

Each logical stream has its own packet count, byte/page counts, first/last
page positions, sequences, stored checksums and granules, EOS granule,
BOS/EOS, header packet indices/first page locations/sizes, codec properties
and warnings. `headers_complete` indicates that the expected codec header
sequence ended; it does not assert codec conformance. Multiplexed and
chained streams are kept separately in discovery order. Unknown codecs
are inventoried but not interpreted; files with no recognized audio stream
are not labeled as audio. The public Audio struct represents the first
recognized audio stream, not a combination of multistream durations.

For completed intact streams, Vorbis and Ogg FLAC duration can be derived
from EOS granules and sample rate. Ogg FLAC prefers a known STREAMINFO
sample count. Opus derives an initial offset from the packet TOC and the
first audio granule, subtracts that offset and pre-skip from the final
granule, and accounts for final-page trimming without decoding audio.
Duration is nil when needed evidence is incomplete. `duration_source`
identifies the calculation. Opus packet TOC duration is read only until the
initial position is established. Codec timestamps are declared, not
independently verified by decoding.

## Limits and safety

- At most 131,072 physical pages scanned, 4,096 page records retained,
  and 64 logical streams observed. Larger page directories are explicitly
  marked incomplete; counting continues up to the scan limit.
- At most 32 MiB of accumulated header packet bytes across streams and
  16 MiB + 8 bytes per packet; only codec headers are retained/reassembled.
  Ogg FLAC is limited to 1,024 metadata packets and 16 MiB + 8 bytes
  reconstructed, then subject to the native FLAC decoder's limits.
- Shared comment decoder limits: 1 MiB structured payload and 4,096 fields
  per header; at most 32 picture tag headers decoded per codec stream.
  Picture data and audio packets are not stored in the returned metadata.
- Truncated pages, gaps in stream sequence numbers, inconsistent packet
  continuations, unsupported versions and unknown mapping families have
  explicit warnings. An invalid capture stops parsing rather than
  searching arbitrary payloads for a false page header.
- Stored page CRCs are reported but not recomputed. The parser does not
  validate codec frames, Vorbis setup internals, FLAC sample MD5, or
  other Ogg codecs (including Theora, Speex and Skeleton).

## References

- [RFC 3533 – Ogg encapsulation](https://www.rfc-editor.org/rfc/rfc3533.html)
- [Vorbis I specification](https://xiph.org/vorbis/doc/Vorbis_I_spec.html)
- [RFC 7845 – Ogg Opus](https://www.rfc-editor.org/rfc/rfc7845.html)
- [RFC 6716 – Opus packet duration](https://www.rfc-editor.org/rfc/rfc6716.html)
- [RFC 8486 – Opus Ambisonics](https://www.rfc-editor.org/rfc/rfc8486.html)
- [FLAC Ogg mapping](https://xiph.org/flac/ogg_mapping.html)
