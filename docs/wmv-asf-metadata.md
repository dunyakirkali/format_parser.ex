# WMV / ASF metadata

Windows Media files use Advanced Systems Format, a GUID-based container for
audio, video and other synchronized streams. The parser recognizes the full
ASF Header Object GUID (and matching partial signatures), not just an
arbitrary four-byte prefix. The existing `:wmv` format atom and `:video`
nature are retained for all ASF files, including audio-only ASF/WMA.

```elixir
video = FormatParser.parse(File.read!("priv/test-generated-wmv2.wmv"))
{video.format, video.width_px, video.height_px}
# => {:wmv, 64, 48}

video.intrinsics.duration_seconds
# => 0.546

Enum.map(video.intrinsics.streams, & &1.type)
# => [:video, :audio]
```

## Coverage

| ASF object / field | Extracted metadata |
| --- | --- |
| Header, Header Extension, Data | Mixed-endian GUIDs, ordered nested object inventory, absolute header/data offsets, declared and available sizes, child count, extension length, data packet count and packet payload offset/available size |
| File Properties | File UUID/size, creation FILETIME and UTC DateTime, declared packet count, play/send duration and preroll, packet size limits, maximum bit rate, broadcast/seekable flags |
| Stream Properties | Stream number and media type, GUIDs, time offset, encryption flags, type-format lengths, error correction type and audio spread parameters |
| Audio/Video format | WAVEFORMAT, EX and EXTENSIBLE, codec tags including WMA variants, rate/channels/depth/alignment/byte rate/codec data; encoded dimensions, bitmap header, video FourCC, pixel depth, resolution, color counts and bounded codec-specific bytes |
| Other media types | JFIF and degradable JPEG dimensions, interchange length; binary/file-transfer type/format GUIDs, sample and compression flags; command/unknown format inventory |
| Extended Stream Properties | Time window, stream and alternate bit rates/buffer windows/fullness, maximum sample size, reliability/seekability/cleanpoint flags, average frame duration/rate when declared, localized names, payload-extension system descriptors and embedded hidden stream headers |
| Stream relationships | Language list, average stream bit rates, priority/mandatory flags, mutual exclusion including grouped records and bandwidth-sharing relationships |
| Content Description, Extended Description, Metadata, Metadata Library | Title, author, copyright, description and rating; ordered repeated typed values (UTF-16LE text, bool, 16/32/64-bit integers, binary, GUID), stream number and language index; stream-scoped pixel aspect ratio, WM/Picture type/MIME/description/size without image payload |
| Codec List, Markers, Script Commands, Branding | Codec names/types/descriptions and bounded information bytes, marker offsets and timing, script command types/timing/parameters (inert), banner size/type and URLs (inert) |
| Index Parameters, Simple Index, Index, Media Object Index, Timecode Index | Declared specifiers, intervals, packet numbers/counts, block positions, bounded relative offsets, timecode ranges/raw timecodes; invalid offset sentinel retained as nil |
| Content protection | Encryption presence at file and stream levels, signature/protection object sizes only, no keys or decryption |

The outer width/height come from a non-hidden video
stream, or another declared visual stream if necessary. Stream order and raw
headers are preserved; primary selection does not imply the player would
select that stream. The duration is the File Properties play duration
(100 ns ticks) minus preroll (milliseconds), if valid and not a broadcast.
This is the header-declared presentation duration, not a reconstruction from
packet timestamps. A frame rate is only derived from Extended Stream
Properties when the file declares its average frame duration; it is not
inferred from file duration or codec name.

## Bounds and limitations

- 4,096 ASF objects and eight nested container levels. Sizes include the
  24-byte object envelope; invalid sizes, count mismatches and truncated
  containers yield partial data. A zero-sized broadcast Data Object retains
  its fixed header and treats the remaining data as opaque, unfinished data.
- Data packet bodies and padding are skipped. A complete Data Object header
  can be read even if its media bytes are truncated. No media sample decoding,
  frame counts or packet-derived timing. Codec-private data, unknown objects
  and unmodeled extensions are opaque bounded prefixes.
- A total decode budget of 8 MiB applies across object values; ordinary
  metadata objects above 1 MiB are not decoded. UTF-16 fields above 8 KiB
  are omitted, binary prefixes are capped at 4 KiB, and variable-length
  record tables retain up to 256 entries. WAVE format decoding sees up to
  4 KiB. Indexes have bounded records (256 simple entries, 32 specifiers,
  64 blocks and 32 entries per block for other indexes); their declared
  counts remain visible. Large index payloads are scanned only for bounded
  headers/records, not copied.
- `complete` describes structural traversal and presence of header/data,
  not schema or media conformance. `metadata_complete` additionally reports
  skipped decoding due to object/decode limits and incomplete typed record
  tables; individual nested records and codecs have their own completeness
  fields. Raw prefixes and omitted unrecognized/unsupported data are not
  a lossless representation. Lengths, object references, index offsets and
  mandatory fields aren't validated against packets.
- No DRM processing, decoder execution, file-transfer extraction, image
  payload extraction, external resources, script execution or command
  interpretation. Reserved/unknown GUIDs are exposed as metadata rather than
  guessed. Private codec headers, detailed encryption structures and
  packet-level extension values are not interpreted.

## Specifications

- [Microsoft Advanced Systems Format specification 1.20.05 (June 2010, mirrored PDF)](https://exse.eyewated.com/fls/54b3ed95bbfb1a92.pdf)
- [Microsoft ASF File Structure](https://learn.microsoft.com/en-us/windows/win32/medfound/asf-file-structure)
- [Microsoft Media Foundation attributes for ASF header objects](https://learn.microsoft.com/en-us/windows/win32/medfound/media-foundation-attributes-for-asf-header-objects)
- [Microsoft ASF format overview](https://learn.microsoft.com/en-us/windows/win32/wmformat/overview-of-the-asf-format)

Two original tiny fixtures were generated with FFmpeg using solid-color
video and silence (WMV2/WMA2, 64×48, 44.1 kHz mono; audio-only WMA1,
32 kHz mono). ffprobe independently confirmed geometry, codec identity,
rates/channels, tags and stream durations (0.546 s and 0.256 s).
The existing WMV fixture has a 30.55 s header/stream duration; ffprobe's
packet-derived container duration is 30.593 s. For the new WMV fixture,
the corresponding container duration is 0.592 s, also distinct from the
header declaration. Extended/hidden streams, typed metadata and advanced
indexes are verified with synthetic specification-shaped structures.
