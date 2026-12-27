# FLAC metadata

Native FLAC (the `fLaC` stream marker) is parsed according to [RFC 9639, section 8](https://www.rfc-editor.org/rfc/rfc9639.html#section-8). No codec, external library, network request, or audio decoding is needed.

```elixir
result = FormatParser.parse(File.read!("priv/test.flac"))

result.format                         # :flac
result.sample_rate_hz                 # 96000
result.num_audio_channels             # 2
result.intrinsics.bits_per_sample     # 24
result.intrinsics.total_samples       # 3828096
result.intrinsics.duration_seconds    # 39.876
result.intrinsics.tags["TITLE"]        # a list, preserving duplicate values
result.intrinsics.metadata_blocks
```

The previous parser returned the encoded channels-minus-one field. The
public `num_audio_channels` now returns the actual channel count (1–8).
Bit depth also uses the actual value, not its encoded minus-one field.
Zero total samples and frame-size bounds mean unknown (`nil`). A zero
sample rate is preserved (non-audio data); duration is unknown in that case.

## Metadata fields

| Block type | Information extracted |
| --- | --- |
| 0 — STREAMINFO | Minimum/maximum block and frame sizes, sample rate, channel count, bit depth, total interchannel samples, duration, stored audio MD5 (lowercase hex; unknown is nil). |
| 1 — PADDING | Padding size, without retaining padding bytes. |
| 2 — APPLICATION | Four-byte application identifier; bounded binary payload prefix and original payload size. |
| 3 — SEEKTABLE | Point count, ordered sample numbers, relative stream offsets, samples per frame, placeholder indicator. Placeholder offset/count values are undefined by FLAC and retained as encoded. |
| 4 — VORBIS_COMMENT | Vendor, declared field count, ordered field names/values, normalized case-insensitive keys, original spelling, malformed raw fields, channel-mask integer when present and valid. All named fields (including ReplayGain, MusicBrainz and custom tags) are preserved as text. |
| 5 — CUESHEET | Catalog number, lead-in samples, CD flag, ordered track numbers and offsets, ISRC, audio/pre-emphasis flags, declared index counts, index numbers and sample offsets. |
| 6 — PICTURE | Numeric and named picture type, MIME, description, declared width/height/depth/indexed color count, payload byte location and size; linked URI without fetching it. |
| 7–126 — reserved; 127 — forbidden | Numeric type, bounded binary prefix and original size; forbidden block types are flagged. |

Each entry in `intrinsics.metadata_blocks` includes the numeric `type`,
symbolic `kind`, `last` flag, absolute file `offset` and `data_offset`,
declared `size`, `available_size`, `complete` (the complete declared
payload was physically present), and decoded `value` (or `nil` if
unavailable). Repeated blocks stay in file order. The `tags` convenience
map groups valid Vorbis fields by uppercase name with values in file order.
Use the block directory if original spelling and ordering matter.

The `streaminfo` map and top-level sample fields are based on the first
block, as required by the format. The `audio_offset` points just past a
complete last metadata block, and `audio_bytes` counts the remaining file
bytes, not verified audio frames. Both are `nil` when the end of metadata
cannot be established. `metadata_complete` means the last metadata block
was found and fully available, not that every field is valid.

## Limits and safety

Parsing stops at the last metadata block. On a truncated header or block,
it returns the observed directory and warnings; missing or invalid
STREAMINFO does not invent a sample rate or channels. Duplicate singleton
blocks and malformed payloads are flagged. This is metadata extraction,
not conformance validation or audio integrity verification.

To bound work on adversarial inputs, the parser inventories at most 4096
blocks, decodes at most 4096 records per structured block and 16384 total,
and budgets 8 MiB of decoded payload bytes. Structured seek, comment and
cue payloads larger than 1 MiB are not decoded. Unknown and application
payloads retain up to 64 KiB with `data_complete` indicating whether
all bytes were retained. Picture MIME, description and link lengths are
bounded to 64 KiB each; image bytes are not retained or decoded, and
picture dimensions are the encoder's declarations, not verified geometry.
A linked URI is never opened, fetched or executed. Cue and seek offsets
are informational; no audio is read at those locations.

Ogg-wrapped FLAC (`:oggflac`) uses the [Ogg metadata parser](ogg-metadata.md),
which reconstructs native metadata blocks from packets. MP4/Matroska wrapping,
prepending ID3 tags, application-specific payload formats, audio frame
decoding, and MD5 verification are outside this native FLAC parser.

## Reference

- [RFC 9639: Free Lossless Audio Codec (FLAC)](https://www.rfc-editor.org/rfc/rfc9639.html), especially section 8.
- [IANA FLAC application block IDs](https://www.iana.org/assignments/flac/flac.xhtml).
