# Matroska and WebM metadata

Both formats use EBML. The parser reads the actual header DocType instead of
looking for a fixed byte offset. It returns a `FormatParser.Video` struct
(`:mkv` or `:webm`), including for audio-only Matroska/WebM containers, as
before. A different explicit DocType is not classified as Matroska.

```elixir
video = FormatParser.parse(File.read!("priv/test-generated-vp9.webm"))
{video.format, video.width_px, video.height_px}
# => {:webm, 64, 48}

video.intrinsics.info.duration_seconds
# => 0.508

Enum.map(video.intrinsics.tracks, & &1.codec_id)
# => ["V_VP9", "A_OPUS"]
```

## Coverage

| Element family | Extracted metadata |
| --- | --- |
| EBML header | DocType, version, read version, maximum ID/size lengths |
| Segment Info | Timestamp scale (default 1,000,000 ns), duration ticks and seconds, title, UTC date (nanoseconds from 2001 plus DateTime), muxing/writing applications, UUIDs, linked segment names, segment families and chapter translations |
| TrackEntry | Number, UID, type, names, languages (including BCP 47), enabled/default/forced/accessibility flags, lacing, codec ID/name/settings/URLs, default duration and derived frame rate, delay, seek preroll, timestamp scale, mappings, track operations and content encodings |
| Video | Pixel and display dimensions, crop, units, interlace/field order, stereo/alpha/aspect-ratio modes, color matrix/primaries/transfer/range/subsampling, mastering chromaticities and luminance, MaxCLL/MaxFALL, projection type/private data/pose |
| Audio | Sampling and output sampling frequencies, channel count, bit depth, emphasis |
| CodecPrivate | Size and first 4 KiB; Opus identification, AVC/HEVC decoder configuration prefixes, AV1 config header, Vorbis identification, FLAC STREAMINFO |
| Tags | Target type/value and repeated target UIDs; ordered, nested SimpleTags with names, text or bounded binary values and language/default flags |
| Chapters | Editions, ordered nested atoms, times in nanoseconds, flags, segment links, track associations, display titles/languages/countries |
| Attachments | Filename, MIME type, description, UID and payload size/completeness (no payload extraction) |
| SeekHead and Cues | Declared segment-relative positions, cue timestamps, track/block positions and references; no dereferencing |
| Segment inventory | Ordered element IDs, absolute offsets, declared and available payload sizes, structural completeness |

The outer width/height describe the coded pixel dimensions of the first enabled
default video track; otherwise the first enabled visual track, then the first
visual track. Track display dimensions use explicit values or, for pixel units,
the coded dimensions less cropping. No display pixels are inferred for other
units where dimensions are absent. Duration comes only from the declared Info
duration, not an estimate from media blocks. The default frame rate is derived
from DefaultDuration, not observed variable frame timing.

## Bounds and limitations

- EBML IDs retain their marker bits; sizes remove them. Known-sized elements
  use declared lengths, including multi-byte encodings. Unknown-sized Segment
  and Cluster are supported. An unknown-sized Cluster stops at a parsed
  level-one element boundary, never by searching arbitrary media bytes.
- Up to 20,000 elements and 16 nested levels are scanned. Text fields above
  4 KiB are omitted; binary fields retain a copied prefix of at most 4 KiB
  and their original available size. Known-sized Clusters, blocks, Void and
  attached data are skipped. A structural error or exceeded limit produces
  partial metadata and `intrinsics.complete: false`; ordinary unknown
  known-sized fields are skipped. Incomplete scalar payloads aren't decoded.
- `complete` indicates structural traversal of the inspected envelope,
  not a validity or conformance certificate. CRCs, cluster contents,
  cross-references, schema ordering and required fields are not validated.
  Only the first Segment/Info/Tracks is interpreted; multiple segments,
  concatenated EBML documents and metadata hidden after a structural error
  are not resolved. Seek/Cues offsets and links are never followed.
- Track and container defaults are provided for selected fields, not every
  schema default. Repeated modeled tags, chapters, targets and mappings
  are retained; unsupported elements aren't promoted into typed fields.
- Codec-private interpretation is limited to the headers listed above.
  There is no decoding of video/audio frames, lacing, subtitles, compressed
  or encrypted data, private codec extensions, attachment contents, or
  embedded cover art. No external files or links are accessed.

## Specifications

- [RFC 8794 — Extensible Binary Meta Language](https://www.rfc-editor.org/rfc/rfc8794)
- [RFC 9559 — Matroska Media Container Format Specification](https://www.rfc-editor.org/rfc/rfc9559)
- [IETF CELLAR Matroska element schema](https://github.com/ietf-wg-cellar/matroska-specification/blob/master/ebml_matroska.xml)
- [Matroska codec mappings](https://www.matroska.org/technical/codec_specs.html)
- [WebM container guidelines](https://www.webmproject.org/docs/container/)

The original small VP9/Opus WebM and AVC/FLAC MKV fixtures use FFmpeg solid
colors and silent audio; geometry, formats, rates, duration, chapters and
attachment presence were independently checked with ffprobe. The files are
test data, not example third-party media.
