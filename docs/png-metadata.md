# PNG metadata coverage

FormatParser.parse/1 returns an existing Image struct with the original IHDR fields
and additional format-specific keys under intrinsics. No new runtime dependencies.
The parser walks chunk envelopes through IEND, so metadata after IDAT is visible.

References: [PNG Third Edition](https://www.w3.org/TR/2025/REC-png-3-20250624/)
and [PNG public extensions](https://w3c.github.io/png/extensions/Overview.html).

| Chunk(s) | Result in intrinsics |
| --- | --- |
| IHDR | bit_depth, color_type, compression_method, filter_method, interlace_method, crc; width and height in Image |
| PLTE | palette (RGB tuples) |
| IDAT | image_data_bytes; chunk envelope, no pixel decoding |
| IEND | chunk envelope and end-of-stream diagnostics |
| tRNS | transparency (grayscale/RGB sample or palette alpha values) |
| cHRM | chromaticity coordinates |
| gAMA | gamma |
| iCCP | icc_profile (name, decompressed binary) |
| sBIT | significant_bits per channel |
| sRGB | srgb_rendering_intent (numeric code) |
| cICP | cicp (primaries, transfer, matrix, range codes) |
| mDCV | mastering_display (primaries, white point, luminance in cd/m²) |
| cLLI | content_light_level (peak and average in cd/m²) |
| tEXt, zTXt, iTXt | text (ordered list; duplicates retained, UTF-8 output, language and translated keyword when present) |
| bKGD | background (grayscale/RGB sample or palette index) |
| hIST | histogram (palette frequency values) |
| pHYs | physical_dimensions (pixels per unit; DPI if metric) |
| sPLT | suggested_palettes (RGBA and frequency) |
| eXIf | exif (embedded TIFF/Exif binary) |
| tIME | modified_at (UTC fields; leap second preserved) |
| acTL, fcTL, fdAT | animation (frame and loop counts, duration of one play), frames (offsets, delay, disposal, blend), frame_data (sequence and compressed length) |
| oFFs | offset (signed position and units) |
| pCAL | calibration (mapping name, original range, equation, units, decimal parameters) |
| sCAL | subject_scale (units, exact decimal strings) |
| sTER | stereo_mode |
| gIFg, gIFx, gIFt | gif_control, gif_application, gif_text (legacy GIF data, including deprecated plain text) |
| dSIG, fRAc | digital_signatures, fractal_parameters (opaque binary payloads; signature verification or unspecified fractal decoding not attempted) |
| Other | unknown_chunks (type and opaque data) |

Every scanned chunk includes its name, length, offset and CRC status in chunks.
Invalid IHDR returns the public unknown-format error rather than raising.
After a valid IHDR, metadata is returned even if the remaining stream is corrupt
or truncated. The warnings list reports detected structural/CRC failures and limits.
No claim of full PNG validity is made: this does not decompress or validate pixel data,
verify digital signatures, or implement an exhaustive conformance checker.

Embedded ICC and Exif are preserved and decoded with shared header/directory readers (see [JPEG metadata](jpeg-metadata.md)); complete nested/vendor-specific semantics are not interpreted.
XMP carried in iTXt is returned as UTF-8 text, not parsed as XML. An independent
shared Exif/ICC/XMP decoder can later be used by PNG, JPEG, TIFF, WebP and other formats.
Private or unspecified chunk semantics cannot be inferred. The parser does not
execute or interpret application data.

The metadata byte budget (16 MiB including compressed and decompressed metadata)
and chunk count limit (10,000) bound extraction; omitted metadata generates warnings.
Pixel data is never inflated. The input is still a binary supplied by the caller.
Decimal strings in pCAL/sCAL preserve the original precision, without floating-point
overflow or rounding.
