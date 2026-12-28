# M4A / ISO BMFF audio metadata

Extracts audio movie metadata without decoding audio samples or using a runtime dependency.
Explicit M4A-family brands (`M4A `, `M4B `, `M4P `, `M4R `, `F4A `, `F4B `)
produce `:m4a`; generic `isom`, `iso2`–`iso9`, `mp41`, `mp42`, `dash` majors
require a completely traversed box structure with at least one audio handler and
no visual handler. Visual tracks and known HEIF/AVIF brands are rejected by this
reader. It does not change the video/image parsers. Files must start with `ftyp`.

| Area | Metadata |
| --- | --- |
| Container | Major/minor/compatible brands; nested box inventory with original absolute header and payload offsets, lengths, UUIDs, including extended 64-bit sizes and size zero. `mdat` bytes are not retained or decoded. |
| Movie / track | Version 0/1 `mvhd`, `tkhd`, `mdhd`, timestamps including raw epoch values, timescale, presentation/media durations, packed language code, track ID, enabled/preview/movie flags, volume, matrix, dimensions, handler names, sound balance, edit lists and track/data references. |
| Sample descriptions | Version 0/1/2 audio entry fields (channel count, sample size, rate, vendor/reference, packet/frame dimensions), codec FourCCs, nested configuration records. |
| Decoder metadata | `esds` MPEG-4 descriptors and AudioSpecificConfig (core and explicit SBR/PS extensions); ALAC decoder config; Opus `dOps`; FLAC `dfLa`; AC-3 `dac3`; `btrt`, channel layout `chan`, format/scheme fields and bounded encryption metadata in `sinf`. Unknown codecs/configurations retain identifiers and bounded raw prefixes. |
| Sample tables | `stts`, signed v1 `ctts`, `stsz` / compact `stz2` including 4-bit entries, `stsc`, `stco` / `co64`, `stss`, `sdtp`, `sbgp` and group description envelopes. Entries and aggregate completeness reported separately. |
| Fragmented files | `trex` defaults, `moof`/`mfhd` sequence, `traf`/`tfhd` overrides, `tfdt` timestamps (v0/v1), `trun` optional fields and per-sample timing, size, flags and composition offsets. Fragment count, observed decode extent, sum of sample durations, media byte counts and sample counts where complete. |
| Metadata | Ordered iTunes `ilst` entries (including repeated and freeform `----` keys), QuickTime numeric key lookup via `keys`, UTF-8/UTF-16, signed/unsigned and finite floating-point values, track/disc numbers, genre IDs, artwork type/size/bounded prefix, Nero chapter list `chpl`, embedded ID3 `ID32`, XMP UUID prefix, legacy `udta` entries including length/language-prefixed text when present. |

`sample_count` counts media samples/packets, not decoded PCM frames. The first
sample description of the first enabled audio track (or first audio track) drives
summary channels, rate and codec. Decoder metadata takes precedence over entry
fields when present. `bits_per_sample` is not invented for lossy AAC. Movie/edit
presentation duration can differ from raw media timing due to priming/padding;
edit lists are preserved, not rendered. Average bitrate is based on compressed
sample payload bytes over media duration, not total file size. For fragmented
files it uses both initial and fragment sample byte totals and summed sample
sample durations (not timestamp gaps), only when known and traversal is complete.
`fragment_summary.decode_duration` describes the observed timeline extent, not
necessarily all of an externally segmented presentation. Header durations, when
provided, are retained separately even for incomplete fragments.

Limits: 10,000 boxes and depth 12; 128 tracks, 32 sample descriptions, 64 config
records per description, 4,096 entries per table/directory, up to 1,000,000
sample sizes or per-run sample fields aggregated; 32 metadata groups, 1,024 tag
items, 32 values per item, up to 65,536 bytes per text value, 4,096-byte opaque
prefixes. Oversized counts or incomplete fields do not justify inventing totals.
Unknown boxes remain inventoried but do not imply their payload was interpreted.

No elementary stream decode, media sample extraction, full ISO BMFF conformance
validation, DRM decryption, arbitrary MPEG descriptor/codec support, PCE/sync
extension interpretation for all AAC object types, all QuickTime legacy text varieties,
XML interpretation, external media retrieval or timeline rendering is attempted.
Data and external reference records are never used as instructions. A standalone
fragment without initialization metadata cannot determine the missing audio
parameters. Unknown or invalid fields remain `nil`, raw/partial, or absent.

## Verification

The checked-in `test-aac-container.m4a`, `test-alac-container.m4a`, and
`test-fragmented-audio.mp4` are synthetic silent signals generated with FFmpeg.
Their metadata was independently inspected with ffprobe: AAC 44.1 kHz stereo,
12 packets, 0.25 s edit / 0.27322 s media; ALAC 48 kHz mono, 24-bit, 3 packets,
0.2 s; fragmented AAC 48 kHz mono, 11 packets, 0.221333 s.
Tests also cover explicit/generic routing, mixed initial/fragment statistics,
64-bit timing/offsets, compact sample sizes, keyed/freeform/repeated tags,
truncated prefixes and traversal limits.

References: [ISO/IEC 14496-12](https://www.iso.org/standard/85596.html),
[Apple QuickTime movie atoms](https://developer.apple.com/documentation/quicktime-file-format/movie_atoms),
[Apple sound sample descriptions](https://developer.apple.com/documentation/quicktime-file-format/sound_sample_descriptions),
[MP4 Registration Authority brands](https://mp4ra.org/registered-types/brands) and
[codec/sample-entry codes](https://mp4ra.org/registered-types/codecs).
