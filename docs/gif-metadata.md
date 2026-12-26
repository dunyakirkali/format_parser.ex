# GIF metadata coverage

`FormatParser.parse(binary)` recognizes GIF87a and GIF89a. Existing width and
height fields refer to the logical screen, which may be larger than any
individual image. The additive `intrinsics` map records GIF metadata without
decoding LZW pixels, drawing text, or requiring third-party runtime packages.

| Structure | Extracted metadata |
| --- | --- |
| Header / logical screen | Version, width/height, color-resolution bits, global palette presence, sort flag and size code, background color index and RGB, raw pixel aspect byte and exact ratio |
| Global / local color tables | Ordered RGB triples, actual entry counts, local versus global palette selection |
| Image descriptor | Pixel offset and dimensions, local palette, interlace, sort and reserved fields |
| Image data | LZW minimum code size, absolute sub-block offset, compressed payload bytes and sub-block count; no pixel decoding |
| Graphic control extension | Raw disposal method and readable name, user-input flag, transparency flag/index, delay in centiseconds and milliseconds, reserved fields |
| Comment extension | Raw ordered sub-blocks and concatenated text bytes |
| Plain text extension | Text grid rectangle, character cell dimensions, foreground/background palette indexes, text bytes and the scoped graphic control |
| Application extension | Identifier, authentication code, ordered data sub-blocks and payload |
| NETSCAPE2.0 / ANIMEXTS1.0 | Observed loop counts (0 means infinite), buffering hints |
| ICCRGBG1012 | Original assembled ICC profile plus decoded header and tag directory |
| XMP DataXMP | Original UTF-8 packet bytes, preserving GIF's special wire framing in application data; exact Adobe magic trailer checked and removed from the reported packet |
| Unknown extension label | Numeric label, ordered raw data sub-blocks |
| Trailer | Absolute offset, trailing-byte count and structural scan completeness |

The ordered `blocks` list retains each absolute offset and observed length.
Graphic controls apply only to the next rendering block (image or plain text);
intervening comments/applications do not consume them. `frames` contains image
descriptors, while `graphic_count` includes plain-text rendering blocks.
`duration_ms` is the summed raw delay of all observed rendering blocks in one
play; it does not apply browser-specific minimum delays or multiply loop counts.
`animated` indicates multiple rendering blocks, and `has_transparency` means a
graphic control declares transparency, not confirmed pixel content.
Loop counts preserve their stored value rather than guessing total playback time.
`scan_complete` indicates structural traversal through the first trailer;
it is not proof of GIF conformance or that image data is decodable.

## Limits

The scanner stops at the first trailer, an unskippable unknown top-level marker,
or incomplete structure. It reports invalid headers/offsets, reserved fields,
invalid palette indexes and truncated sub-blocks as diagnostics. Traversal is
bounded to 10,000 blocks (plus the trailer), 250,000 variable data sub-blocks,
and 16 MiB copied extension metadata; fixed-size palettes and headers are also
bounded by the block limit. Large extension payloads are omitted with warnings;
image data is skipped without copying. Unknown application data and malformed
ICC/XMP data are retained within those limits. XMP XML is not interpreted.

References: [CompuServe GIF89a specification](https://giflib.sourceforge.net/gifstandard/GIF89a.html),
[GIF application extension notes](https://giflib.sourceforge.net/whatsinagif/bits_and_bytes.html),
[ICC specification, Appendix B.5](https://www.color.org/specification/ICC1v43_2010-12.pdf),
and [Adobe XMP Specification Part 3](https://cdm.thedigitalwalters.org/Data/DigitalGalen/Documents/External/XMP/XMPSpecificationPart3.pdf).
