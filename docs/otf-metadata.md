# OpenType CFF metadata

Standalone OpenType SFNT files with the `OTTO` signature return `:otf`
from `FormatParser.parse(binary)`. The `intrinsics` map contains the same
bounded SFNT directory, checksum, localized names, global metrics, cmap,
layout, variation and color metadata described in the
[TrueType guide](ttf-metadata.md), except that `loca` is not required for
CFF outlines. Horizontal and optional vertical metric arrays are still
aggregated; glyph outlines are neither decoded nor returned.

The additional `cff` key describes either the CFF1 (`CFF `) or CFF2
(`CFF2`) table:

- Version and header size, CFF1 name/offset size, top DICT and custom
  string INDEX counts/encoded bytes; CFF2 direct top DICT length.
- Global subroutine and per-font CharStrings INDEX counts, byte extents
  and offsets; compares CharStrings with `maxp` glyph count.
- Selected top DICT numeric operands (font bounding box, matrix,
  fixed pitch, italic angle, underline metrics, charstring type) and
  named CFF1 string fields, CID registry/ordering/supplement and CID
  properties. Standard SIDs are reported as identifiers rather than
  resolving the complete standard string table.
- Predefined CFF1 charset/encoding identifiers or custom charset
  formats 0/1/2, encoding formats 0/1 and supplements, with bounded
  glyph/range counts. CID fonts do not expose an encoding.
- Private DICT location/size, declared default/nominal width, selected
  stem metrics and counts of blue/snap entries; local subroutine INDEX
  extent/count without bytes.
- FDArray count and per-font private dictionary/FontMatrix and font name
  SID descriptors, FDSelect formats 0/3/4 with range counts and index
  validation. CFF2 variation store length, region/axis and item-data
  counts when a bounded standard header and region list are present.

## Limits

Only one top dictionary is accepted in a standalone CFF1 OpenType file.
The shared SFNT limits apply (selected table at most 8 MiB); CFF INDEXes
are capped at 65,535 objects, FDArray at 256, each DICT at 64 KiB, 4096
tokens and 513 operands. Selected strings are capped at 4096 bytes.
Custom charset/encoding/FDSelect are inventories, not semantic mappings.
DICT operands describe encoded values, not fully default-expanded or
validated font properties. CFF2 blend operands are omitted, and the
variation store body is not evaluated. Subroutines and CharStrings are
opaque; neither font program logic nor PostScript code, glyph outlines,
hint programs, SVG, bitmap payload, or embedded scripts are returned or
executed. The [WOFF1 parser](woff-metadata.md) reuses the CFF readers. Standalone CFF, TTC and WOFF2 decoding are not supported.
Unknown operators are not exposed; unsupported records or malformed
bounds may result in partial descriptors and warnings, not a proof of
font validity. See `warnings` and `complete`.

## Independent validation

The existing Pecita OpenType fixture has 4,752 glyphs and 4,751 Unicode
codepoints, a CFF1 custom string INDEX of 4,523 objects and 2,639 local
subroutines (fontTools 4.60.2). Original generated CFF1 and CFF2 fixtures
were created from simple geometric outlines with fontTools, independently
reopened with checksum verification, and contain five glyphs/four
Unicode codepoints, shared names, GPOS/GSUB, CPAL/COLR, and a CFF2 FDArray
with one private dictionary and an fvar axis. Tests also generate bounded
CID and CFF2 structural examples and malformed INDEX/DICT data.

## References

- [OpenType SFNT specification](https://learn.microsoft.com/en-us/typography/opentype/spec/otff)
- [OpenType CFF table](https://learn.microsoft.com/en-us/typography/opentype/spec/cff)
- [Adobe Technical Note #5176: Compact Font Format](https://partners.adobe.com/public/developer/en/font/5176.CFF.pdf)
- [OpenType CFF2 table](https://learn.microsoft.com/en-us/typography/opentype/spec/cff2)
