# AVI and OpenDML metadata

AVI is a little-endian RIFF container. `FormatParser.parse/1` identifies the
outer RIFF AVI signature and extracts metadata from the initial AVI segment
and subsequent OpenDML AVIX segments without decoding picture or sound samples.

```elixir
video = FormatParser.parse(File.read!("priv/test-generated-raw.avi"))
{video.format, video.width_px, video.height_px}
# => {:avi, 64, 48}

video.intrinsics.duration_seconds
# => 0.5

Enum.map(video.intrinsics.streams, & &1.type)
# => ["vids", "auds"]
```

## Coverage

| Chunk / list | Extracted metadata |
| --- | --- |
| RIFF AVI / AVIX | Ordered nested chunk inventory with absolute header/payload offsets, declared and available sizes, list type and completeness |
| `avih` | Main dimensions, initial and total frames, microseconds/frame, approximate rate, stream count, buffer/padding/byte-rate hints, raw and decoded flags |
| `strl` / `strh` | Ordered stream number, type and handler FourCC, priority/language, flags, timebase, sample length/size, duration/start, quality, buffer size, destination rectangle |
| `strf` (video) | DIB header variants, signed height/top-down orientation, pixel depth, compression code or FourCC, dimensions, resolution, color masks, bounded palette, raw format extension |
| `strf` (audio) | Shared WAVEFORMAT/EX/EXTENSIBLE parser: format tag/codec, rate, channel count, sample depth, block alignment, byte rate, codec-specific extensions where recognized, subformat GUID, PCM valid bits and speaker positions |
| `strn`, `strd` | Stream name, bounded codec initialization/driver-specific bytes |
| `odml/dmlh`, `vprp` | Extended total frame count, format/video standard, refresh, horizontal/vertical signal dimensions, frame aspect ratio, fields and field geometry |
| `INFO`, `IDIT`, `CSET` | Ordered repeated INFO FourCC/value and raw bytes, recording date string, character set fields |
| `idx1` | Legacy index entries, chunk IDs/offsets/sizes and keyframe/list/no-time flags |
| `indx`, `ix##` | OpenDML super, standard and field index headers, 64-bit base/absolute offsets, entry sizes/ticks, keyframe flags and second-field offsets; indexes inside nested rec lists in movi are included |
| Data indexes `indx`, `##ix` | OpenDML timecode samples/discontinuities, frame fraction/rate code, user/color/pulldown data where present, reel ID bytes and bounded film transfer log metadata |

The outer width/height prefer the main AVI movie dimensions, falling back to
the first enabled video stream's DIB dimensions (or first video stream if all
are disabled). A negative DIB height is preserved as the signed declaration,
with positive dimensions and an explicit top-down flag. A stream's sample
rate is derived from rate/scale and its duration from length × scale/rate.
For audio this is the stream's sample-unit rate, not necessarily the encoded
audio's actual sample rate, which is independently reported in its format.
The file duration is the maximum declared timed stream end; extended OpenDML
frame count and the primary video timebase can extend it. Main-header
microseconds/frame is a fallback if video stream timing is unavailable.
These are header declarations, not measurements against decoded samples.

## Bounds and limitations

- RIFF chunk lengths include the payload, not the header/pad. The reader
  respects segment/list boundaries and odd-length padding; known siblings
  can still be inspected after an incomplete nested list. Invalid lengths,
  missing padding, incomplete traversal or trailing bytes result in
  `intrinsics.complete: false`; readable metadata remains available.
- Limits: 8,192 metadata chunks, 100,000 inspected media chunk headers,
  12 nested levels, and at most 4,096 index summaries. At most 256 records
  per index and 16,384 total index records are retained. The available and
  declared counts remain distinct from the retained entries;
  `entries_complete` indicates whether all declared records were retained.
  Known-size media payloads are skipped. When the media-header budget is
  exhausted, parsing continues beyond the enclosing movi list, if possible.
- Text and raw metadata are limited to 4 KiB per field; larger text fields
  are omitted, binary extensions retain size and bounded prefix. WAVE format
  decoding sees at most 4 KiB of input; DIB header decoding is capped at
  64 KiB, palette at 256 colors, field framing at 16 records.
- INFO strings are byte strings terminated at NUL. The CSET codepage
  declaration is retained but legacy text is not transcoded to UTF-8.
  Unknown chunks have inventory entries, not arbitrary payload copies.
- `complete` describes inspected RIFF traversal, not complete schema or
  media validation. Index entry completeness is separate. Offsets are
  declarations and not resolved against actual samples; legacy idx1 offset
  conventions vary. No arbitrary seeks, decoder execution or external
  references. No scan of encoded frames, dynamic palette changes, video
  bitstream codec parameters, audio sample payload, or subtitle content.
  Nonstandard index types are opaque, and source timecode is not converted
  to wall-clock timestamps; proprietary film log contents remain opaque.

## Specifications

- [Microsoft AVI RIFF File Reference](https://learn.microsoft.com/en-us/windows/win32/directshow/avi-riff-file-reference)
- [Microsoft AVISTREAMHEADER](https://learn.microsoft.com/en-us/previous-versions/ms779638(v=vs.85))
- [OpenDML AVI File Format Extensions v1.02 (1997 committee specification)](https://www.jmcgowan.com/odmlff2.pdf)
- [Library of Congress OpenDML format description](https://loc.gov/preservation/digital/formats/fdd/fdd000442.shtml)

The new small AVI fixtures use FFmpeg solid-color video and silence.
Independent ffprobe checks confirmed RGB/PCM at 64×48, 10 fps and 0.5 s,
and MJPEG/MP3 at 64×48, 8 fps and 0.625 s. Existing H.264/AAC AVI metadata
was also independently checked. Multi-segment, super/field/data index,
palette, WAVE extensible and malformed examples are synthetic structural
tests; no multi-gigabyte OpenDML media file is committed.
