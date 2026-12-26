# ICO and CUR metadata

Windows icon and cursor files may contain multiple images of different sizes
or color depths. FormatParser identifies standalone ICO and CUR files by the
little-endian directory header, not by their extensions.

The top-level image dimensions still represent the first directory entry, as
in earlier versions. The existing `num_color_palette`, `color_planes`,
`bits_per_pixel`, and cursor hotspot fields remain available when applicable.
The multi-byte directory fields are now correctly decoded as little-endian
(the existing ICO fixture has 1 plane and 32 bits per pixel, not 256 and 8192).

| Structure | Extracted metadata |
| --- | --- |
| Directory | Type, declared and parsed image count, file size, entry inventory |
| Entry | Raw width/height bytes (zero means 256), dimensions, palette count, reserved byte, planes/bit depth for ICO, hotspot X/Y for CUR, absolute payload offset and length |
| PNG payload | Full bounded PNG reader metadata (including text, Exif, ICC, color and chunk inventory), dimensions, calculated bits per pixel and alpha/transparency indicators |
| DIB payload | Shared BMP DIB header decoder: header type, signed stored dimensions, bit depth, compression, resolution, palette and color fields, inline/external masks, V4/V5 fields |
| DIB palette | Declared/read color count, palette offset, RGB/RGBQUAD fields |
| DIB bitmap layout | Actual image height (half the stored doubled height), row order, XOR pixel bitmap and 1-bpp AND mask offsets, DWORD-aligned strides, expected and available bytes, mask presence |
| DIB profiles | Bounded V5 embedded ICC or linked profile filename reference, never followed |
| Diagnostics | Truncated directories and payloads, out-of-range/overlapping offsets, invalid hotspots, dimension/bit-depth disagreements, unknown headers, incomplete palettes/masks and resource limits |

Image metadata offsets inside an entry are relative to its payload; the
entry's `data_offset` is relative to the ICO/CUR file. A PNG entry stores its
unmodified PNG dimensions; a DIB's stored height accounts for both bitmaps.
The directory dimensions are preserved even when they disagree with payload
dimensions. The cursor hotspot is relative to that entry.

```elixir
icon = FormatParser.parse(File.read!("priv/test.ico"))
icon.intrinsics.image_count
# 9
Enum.map(icon.intrinsics.entries, & &1.width_px)
# [256, 128, 96, 72, 64, 48, 32, 24, 16]
hd(icon.intrinsics.entries).encoding
# :png
```

Limits: 512 directory entries, 16 MiB aggregate inspected payload bytes, eight
nested PNG inspections, 64 KiB per DIB header, 256 palette entries per DIB,
and 1 MiB per DIB profile. Further entries retain directory fields and report
limits. Pixel arrays, actual alpha samples and XOR/AND mask pixels are not
decoded. Nonstandard compression schemes retain available header fields
without guessing their bitmap layout. ANI animations, executable resource
groups and OS-specific icon selection are outside scope.

## References

- Microsoft: [ICO file format: monochrome](https://devblogs.microsoft.com/oldnewthing/20101018-00/?p=12513)
- Microsoft: [Color DIB icons](https://devblogs.microsoft.com/oldnewthing/20101019-00/?p=12503)
- Microsoft: [Alpha-blended icons](https://devblogs.microsoft.com/oldnewthing/20101021-00/?p=12483)
- Microsoft: [PNG icons](https://devblogs.microsoft.com/oldnewthing/20101022-00/?p=12473)
- Microsoft: [Bitmap header types](https://learn.microsoft.com/en-us/windows/win32/gdi/bitmap-header-types)
- Microsoft: [BITMAPV5HEADER](https://learn.microsoft.com/en-us/windows/win32/api/wingdi/ns-wingdi-bitmapv5header)
