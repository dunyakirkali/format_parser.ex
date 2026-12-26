# BMP metadata coverage

`FormatParser.parse(binary)` recognizes single-image BM files, preserves
existing image dimensions, and adds parsed DIB metadata. A negative Windows
height means a top-down bitmap; `height_px` is the absolute pixel height and
the original signed value is retained. No new runtime dependencies.

| Area | Extracted metadata |
| --- | --- |
| File header | Declared and actual file size, reserved words, absolute pixel offset, DIB size and trailing-byte count |
| 12-byte BITMAPCOREHEADER | Unsigned width/height, planes and bit depth, RGBTRIPLE palette |
| 16–64-byte OS/2 BITMAPINFOHEADER2 | Unsigned dimensions, planes/bit depth, compression (incl. Huffman 1D and RLE24), image size, resolution, palette counts, units, recording/rendering, halftone dimensions, color encoding, identifier |
| 40-byte BITMAPINFOHEADER | Signed dimensions, planes, depth, compression code/name, image byte size, X/Y pixels per meter, used/important colors |
| 52/56-byte V2/V3 headers | Inline RGB/alpha bit masks |
| 108-byte BITMAPV4HEADER | Inline masks, color space code/name, exact signed 2.30 XYZ endpoints, exact unsigned 16.16 gamma |
| 124-byte BITMAPV5HEADER | V4 fields plus rendering intent, DIB-relative profile offset/size, reserved field |
| Color masks | External RGB/RGBA bitfields after 40-byte headers; inline masks for larger headers; implicit BI_RGB defaults separately labelled |
| Color table | Declared and observed entry counts, table offset/length, ordered RGB triples or RGBQUADs including reserved byte |
| Pixel layout | Top-down/bottom-up order, valid pixel offset, row stride and calculated image byte size for ordinary uncompressed single-plane bitmaps, byte range available |
| Embedded ICC | Original profile bytes and shared ICC header/tag directory result |
| Linked ICC | Raw filename bytes (Windows encoding not guessed); never opened or fetched |
| JPEG/PNG compression modes | Nested Image metadata via existing JPEG/PNG parsers, when payload is bounded and well-formed |
| Unknown variants | Size and raw header bytes retained within the header budget |

Classic Windows 40/52/56/108/124-byte headers take precedence over ambiguous
OS/2 shortened sizes. Other recognized OS/2 sizes are 16, 20, 24, 28, 32,
36, 44, 48, 60 and 64 bytes; omitted trailing fields default to zero. BMP
file signatures other than BM, OS/2 arrays/icons/pointers, raw DIB resources,
proprietary headers and pixel-format-specific private data are not interpreted.

## Limits

The parser bounds DIB headers to 64 KiB, palette entries to 4,096 and embedded
profiles and JPEG/PNG payloads to 16 MiB each. It respects declared file size
when plausible and warns about inconsistent sizes, invalid offsets, truncated
data, and overlapping profile references. Unknown compression codes remain
numeric. Row stride is calculated only for ordinary uncompressed single-plane
images; it is not guessed for compressed data. Pixel contents, RLE/Huffman
decompression, color transforms and full conformance checking are out of scope.
All metadata is derived from the supplied file; profile links do not cause I/O.

References: [Microsoft BITMAPFILEHEADER](https://learn.microsoft.com/en-us/windows/win32/api/wingdi/ns-wingdi-bitmapfileheader),
[bitmap header types](https://learn.microsoft.com/en-us/windows/win32/gdi/bitmap-header-types),
[BITMAPINFOHEADER](https://learn.microsoft.com/en-us/previous-versions/dd183376%28v%3Dvs.85%29),
[BITMAPV4HEADER](https://learn.microsoft.com/en-us/windows/win32/api/wingdi/ns-wingdi-bitmapv4header),
[BITMAPV5HEADER](https://learn.microsoft.com/en-us/windows/win32/api/wingdi/ns-wingdi-bitmapv5header),
[IBM OS/2 Warp Presentation Manager Programming Reference, Vol II](https://www.bitsavers.org/pdf/ibm/pc/os2/OS2_3.x/G25H-7191-00_OS2_WARP_V3_Presentation_Manager_Programming_Reference_Volume_2_Oct94.pdf#page=711).
