# JPEG XL metadata

`FormatParser.parse/1` recognizes both the raw `FF 0A` JPEG XL codestream
and the JPEG XL file-format container. The result is a
`%FormatParser.Image{format: :jxl}`. Width and height describe the encoded
canvas; orientation-adjusted dimensions are separate.

## Codestream fields

| Metadata | Extracted fields |
| --- | --- |
| Size header | Compact multiples of eight, explicit dimensions, fixed aspect-ratio codes, encoded width/height |
| Image metadata | Orientation (1–8), optional intrinsic size, optional preview size, animation presence and global timing |
| Sample representation | Integer/floating-point sample depth, exponent depth, 16-bit modular-buffer sufficiency flag |
| Extra channels | Ordered type, bit depth, downsampling shift, original name bytes, alpha association, spot-color RGBA/solidity, CFA channel |
| Color | XYB-encoded flag, color space, embedded ICC presence, enumerated or custom white point and RGB primaries (xy coordinates), transfer function or gamma, rendering intent |
| Tone mapping | Intensity target, minimum nits, relative flag, linear threshold, binary16 values |
| Extensions | Extension indices and declared bit lengths; unknown extension payloads skipped |
| Completeness | `metadata_header_complete`, bit position at end of image metadata (including signature), warnings for unsupported, truncated or bounded headers |

The default image metadata bundle is expanded into explicit defaults. For a
custom intrinsic size or preview, the encoded size and ratio code are reported.
Top-level dimensions are **not** rotated; use `display_width_px` and
`display_height_px` for orientation-aware sizing. Animation loop count zero
means infinite. Global timing is the numerator/denominator tick rate, not
an inferred duration. Extra channel names are bytes, not assumed UTF-8.

## Container boxes

| Box | Extracted fields |
| --- | --- |
| `JXL ` | Signature |
| `ftyp` | Major/compatible brands and minor version |
| `jxlc` | Whole-codestream size and header prefix |
| `jxlp` | Fragment index, final bit, offset, byte count; contiguous prefix assembled across metadata boxes; version 1 allows out-of-order physical boxes |
| `jxll` | Codestream level |
| `Exif` | TIFF offset relative to the bytes after the four-byte offset field; decoded with the shared Exif reader |
| `xml ` | Uncompressed XML/XMP bytes, not evaluated |
| `jxli` | Frame-index count, timebase numerator/denominator, each indexed frame's byte-offset delta, cumulative codestream offset, ticks and frame count |
| `brob` | Original four-byte box type, compressed byte count, retained compressed bytes |
| `jumb`, `jbrd` | Identified JUMBF and JPEG reconstruction data, raw payload |
| Other boxes | Ordered type, size, offset, header size, data offset and length; bounded raw payload |

32-bit, extended 64-bit and to-end sizes are supported. Box inventory does not
include raster bytes. `codestream_complete` means the container supplies a
single whole box or a contiguous, final-flagged fragment sequence; it does not
certify that the raster is decodable.

## Scope and limits

- No external process, native extension or runtime package is used.
- Container headers are scanned up to 10,000 boxes; at most 512 KiB of a
  container codestream prefix is reconstructed. Non-codestream metadata is
  retained up to 1 MiB per box and 8 MiB total; omitted payloads remain in the
  inventory. Extra channel count is limited to 256, frame-index records to
  4,096. No declared raster or frame offset is followed.
- Raw or compressed pixel data, individual codestream frame headers/durations,
  custom transform data and entropy-coded ICC profiles are not decoded.
  Embedded ICC presence is identified; the ICC bytes cannot be assumed to
  appear verbatim in the bitstream.
- Brotli-compressed metadata boxes, JPEG reconstruction data and JUMBF
  internals are preserved opaque (subject to retention limits); no
  decompressor or XML parser is invoked. Full conformance checking is not
  attempted. A detectable prefix can be malformed or incomplete.
- Metadata tests include original synthetic images encoded by libjxl 0.13.0:
  RGB 96×64, RGBA 13×17, 16-bit grayscale 15×19, two-frame 32×24 animation
  and a fragmented 96×64 container with original Exif/XML metadata. Verified
  with `jxlinfo`; encoders are only fixture-generation tools.

## References

- [JPEG XL overview and ISO/IEC 18181 parts](https://jpeg.org/jpegxl/)
- [libjxl size and animation field definitions](https://github.com/libjxl/libjxl/blob/main/lib/jxl/headers.cc)
- [Image metadata field definitions](https://github.com/libjxl/libjxl/blob/main/lib/jxl/image_metadata.cc)
- [Color encoding fields](https://github.com/libjxl/libjxl/blob/main/lib/jxl/color_encoding_internal.cc)
- [Integer and extension encodings](https://github.com/libjxl/libjxl/blob/main/lib/jxl/fields.cc)
- [Reference box and frame-index writer](https://github.com/libjxl/libjxl/blob/main/lib/jxl/encode.cc)
- [Reference fragment reader](https://github.com/libjxl/libjxl/blob/main/lib/jxl/decode.cc)
