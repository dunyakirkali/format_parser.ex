# WebP metadata coverage

The existing `FormatParser.parse(binary)` API returns an Image struct with the
WebP canvas dimensions (VP8X when present, otherwise the top-level VP8/VP8L
header) and an additive `intrinsics` map. No runtime dependencies are added.

References: [RFC 9649](https://www.rfc-editor.org/rfc/rfc9649.html),
[WebP RIFF container](https://developers.google.com/speed/webp/docs/riff_container),
[VP8 bitstream (RFC 6386)](https://www.rfc-editor.org/rfc/rfc6386.html),
and [WebP lossless bitstream](https://developers.google.com/speed/webp/docs/webp_lossless_bitstream_specification).

| Chunk / structure | Extracted metadata |
| --- | --- |
| RIFF | Declared RIFF size, trailing byte count, structural scan completeness |
| VP8X | Canvas dimensions, raw feature flags, reserved bits, ICC/alpha/Exif/XMP/animation flags |
| VP8 | Lossy key-frame header, width and height, scaling codes, codec version, show-frame flag, first partition size |
| VP8L | Lossless width and height, alpha hint, version |
| ALPH | Compression, preprocessing, filter and reserved codes; alpha payload length |
| ICCP | Original profile bytes plus decoded ICC header and tag directory |
| EXIF | Original Exif/TIFF bytes (with or without Exif prefix) and shared Exif reader result |
| XMP | Original XML packet; no XML interpretation or external entities |
| ANIM | BGRA background color, loop count, infinite-loop indicator |
| ANMF | Frame rectangle (pixel offsets and dimensions), duration in milliseconds, blend/disposal flags, child chunk inventory and individual image/alpha headers |
| Unknown | FourCC, offset, declared length, padding byte if present, original payload within the metadata budget |

`encoding` is :lossy, :lossless or :mixed when image headers can be read.
`has_alpha` reports a declaration or hint from the metadata, not decoded pixel
transparency. `frames` contains observed frame headers in file order;
`duration_ms` is their summed raw duration for one play, not a playback
estimate for the entire loop or a browser-specific minimum-delay adjustment.
The ordered `chunks` inventory retains repeated chunks and their absolute
offsets. Nested ANMF children are inventoried separately, with absolute offsets.
Raw ICC/Exif/XMP payloads are accessible through the original chunk and the
profile lists. Truncated chunks retain their declared and available lengths.

## Limits

RIFF's declared boundary is honored even if extra data follows. Invalid headers,
bad padding, incomplete chunks, reserved fields, frame-size mismatches and
out-of-canvas rectangles, unreadable embedded profiles and inconsistent feature flags are reported as diagnostics, not exceptions.
`scan_complete` indicates structural traversal of the declared chunk data and
does not certify bitstream conformance. The scanner bounds all top-level and
frame subchunks to 10,000 and copied metadata payloads to 16 MiB in total.
Malformed or excess metadata can be skipped with warnings.

No image or alpha decompression, entropy-decoding, compressed VP8 coding
parameters, lossless transforms, color conversion, animation rendering or full
format conformance validation is attempted. Shared Exif/ICC reader limits and
opaque private metadata are described in the [JPEG coverage guide](jpeg-metadata.md).
