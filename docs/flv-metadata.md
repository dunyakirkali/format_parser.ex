# FLV metadata

Flash Video files contain an FLV v1 header, interleaved audio/video/script
tags, and back-pointers. The parser reads metadata from legacy FLV and
Enhanced RTMP v2 tags without playing the file or executing its scripts.

```elixir
video = FormatParser.parse(File.read!("priv/test-generated-avc-aac.flv"))
{video.format, video.width_px, video.height_px}
# => {:flv, 64, 48}

video.intrinsics.duration_seconds
# => 0.667

Enum.map(video.intrinsics.tracks, & &1.codec)
# => [:avc, :aac]
```

## Coverage

| Element | Extracted metadata |
| --- | --- |
| FLV header | Version, audio/video flags, data offset, bounded header extension, initial previous-tag size |
| Tag inventory | Absolute tag/data offsets, declared and available sizes, type, signed 32-bit timestamp and raw bits, filter flag, stream ID, back-pointer validation, bounded media envelopes |
| Script tags / AMF0 | Ordered typed values: numbers, booleans, short/long UTF-8 strings, objects, ECMA and strict arrays, null/undefined, dates, XML, typed objects and reference indexes. Duplicate keys retained; onMetaData convenience map, cue points, XMP/script metadata and wrapped @setDataFrame |
| Legacy video | Video codec ID, frame type, command markers, AVC packet kind and signed composition offset, VP6 crop adjustment declaration, Sorenson H.263/ScreenVideo header geometry, AVC SPS coded/cropped geometry |
| Legacy audio | Sound format ID, nominal rate/size/channels, PCM/Nellymoser/Speex signaling, actual MP3 frame header, AAC sequence AudioSpecificConfig (rather than assuming legacy stereo/44.1 kHz flags) |
| Enhanced video | FourCC, track ID, packet type, AVC/HEVC/VVC signed CTS and CodedFramesX, AVC/HEVC SPS geometry and configuration records, AV1/VP8/VP9 configuration headers, raw VVC and MPEG-2 TS sequence configuration, packet metadata |
| Enhanced audio | FourCC/track ID, AAC AudioSpecificConfig, OpusHead, FLAC STREAMINFO, MP3 frame header, multichannel custom/native/unspecified signaling, sequence/end and silence markers, AC-3/E-AC-3 FourCC |
| Enhanced multitrack | OneTrack, ManyTracks, ManyTracksManyCodecs and bounded ModEx records including declared sub-millisecond offsets; onMetaData track-ID info maps |
| Timing and indexes | Tag totals/bytes by type, per-track coded/config/end counts, first/last and min/max DTS/PTS, observed video packet-rate estimate, declared frame rate, observed keyframe offsets/times, declared keyframes times/filepositions |
| Diagnostics | Filtered tag count, truncation/back-pointer and metadata-limit warnings, structural and metadata completeness |

The primary video track is track ID 0 if observed, otherwise the first
observed video track. The outer dimensions prefer available codec-header
geometry (including AVC and HEVC SPS cropping) and fall back to the
declared metadata. Encoded and cropped SPS dimensions remain separately
available. No full AVC/HEVC syntax beyond geometry is decoded.

The declared onMetaData duration is preferred. Without it, the maximum
observed coded-packet presentation timestamp is a lower-bound estimate of
the end, labelled `:observed_presentation_end`; it does not include an
inferred final sample duration. Raw FLV timestamps (signed milliseconds per
the FLV v1 specification) and signed composition offsets are distinct.
ModEx nanosecond offsets are retained separately, not added to the
millisecond aggregate. Declared framerate and observed coded-packet cadence
are separate, as are declared keyframe descriptors and observed tag offsets.
Offsets are not dereferenced.

## Bounds and limitations

- Scan at most 100,000 tags. Keep the first 4,096 tag inventory entries,
  first 1,024 observed keyframes and counts for all scanned tags. Track IDs
  are byte-sized, at most 32 tracks are read per multitrack message, and
  modifier chains are limited to eight records. Unknown/invalid media
  signaling stops interpretation of the affected track/message, not the
  whole file. Structural failures remain distinguishable from unsupported
  metadata.
- At most 256 parsed script/packet metadata events, with a combined 8 MiB
  configuration/AMF payload decode budget; 1 MiB per AMF message and
  64 KiB per codec configuration, at most 16 configurations per track.
  AMF limits are 8,192 values, 16 nested levels, 4,096 strict-array values
  and 8 KiB text; oversized text and invalid UTF-8 remain bounded
  descriptors, and AMF3 or unsupported markers stop decoding that event.
  AMF0 ECMA array counts are approximate, not terminators. References are
  identifiers only. Keyframe pairs retain at most 1,024 valid entries.
- Configuration prefixes are copied up to 4 KiB, and shared codec header
  decoders may retain bounded extra configuration bytes or NAL directories.
  Unknown/proprietary codec headers remain opaque. VVC, AC-3/E-AC-3 and
  MPEG-2 TS sequence headers are not fully decoded; dimension fallback is
  metadata for codecs without implemented geometry parsing (e.g. AV1/VP9
  and VP6). HEVC/AVC parse the first bounded SPS only, not VUI timing,
  slice data or later SPS NAL units inside coded samples.
- The parser never reconstructs coded audio/video samples, executes
  ActionScript, resolves AMF references or objects into runtime classes,
  follows external links, decrypts filtered tags, or validates index targets.
  Filtered payloads are skipped entirely. Unknown tags remain inventory-only.
  Header/sample size flags, tag count, duration and keyframes are metadata
  declarations/observations rather than a file-conformance certificate.
- Per-track and per-tag completeness indicate the inspected scope,
  not full decoding. Structural `complete` indicates bounded traversal and
  valid back-pointers; `metadata_complete` additionally reflects skipped,
  invalid or incomplete metadata. Inventory/keyframe/configuration limits
  have separate flags.

## Specifications

- [Adobe Flash Video File Format Specification 10.1 (Adobe PDF, Annex E)](https://ossrs.io/lts/en-us/assets/files/video_file_format_spec_v10_1-95842d5d9c6e7091c510b72655ea9df7.pdf)
- [Adobe AMF0 specification (Adobe PDF)](https://ossrs.io/lts/en-us/assets/files/amf0_spec_121207-ac97fd4db9408706cd816b681ca3918c.pdf)
- [Veovera Enhanced RTMP v2](https://veovera.org/docs/enhanced/enhanced-rtmp-v2)
- [ITU-T H.264](https://www.itu.int/rec/T-REC-H.264/)
- [ITU-T H.265](https://www.itu.int/rec/T-REC-H.265/)

Four original small FFmpeg fixtures contain only solid-color video and
silent audio (or no audio). Independent ffprobe checks confirmed:
legacy FLV1/MP3 64×48, 6 video/21 audio packets, 0.525 s; AVC/AAC 64×48,
6 video/25 audio packets, 0.667 s; enhanced HEVC/Opus 64×48, 4 video/26
audio packets, 0.751 s; cropped AVC with no script metadata 62×46, 2 video
packets. The existing VP6/MP3 file was also independently checked.
Advanced multitrack/ModEx and metadata malformed cases are verified using
synthetic specification-shaped tags, not an actual multi-track live stream.
