# Windows FON font metadata

`FormatParser.parse(binary)` returns `:fon` only for an MZ/NE Windows
resource-only font library with at least one bounded readable FNT resource
(version 2.0 or 3.0). The previous generic MZ signature check has been
replaced: standalone DOS/PE, OS/2 and code-bearing NE modules are not
classified as fonts. Standalone FNT was not previously recognized and
has not been added as a new format atom.

## Extracted metadata

- NE header and directory: checked MZ header pointer, NE signature,
  zero loaded segments/initial code and stack addresses, target OS,
  linker/expected Windows version, resource table bounds, alignment
  shift, actual resource count; numeric FONT (8) and FONTDIR (7)
  resources with identifiers or bounded named labels, flags,
  file-relative offsets and lengths, overlap and bounds validation.
  Other resource types are counted and their ranges are checked, but
  their payloads are not read.
- Each FNT font: version and declared byte size, copyright,
  face/device names, outline type (bitmap/vector), raw type flags
  and external bitmap/device indicators, point size, horizontal/
  vertical resolution, ascent and leading, italic/underline/
  strikeout, weight, charset identifier/name, pixel/grid dimensions,
  pitch/family, average/maximum width, bitmap row bytes, first and last
  character codes and count, default/break codes (relative indices
  interpreted within the declared character range). Character codes
  are not assumed to be Unicode. Legacy ASCII labels are decoded with
  CP1252 fallback, not guessed from the glyph charset.
- FNT version 3 extended format flags (fixed/proportional, ABC,
  color indicators), A/B/C spacing and color table offset, presence
  of bitmap pointer (not its memory address), declared bits offset.
  An external bitmap pointer is never dereferenced.
- Monochrome bitmap glyph-table inventory: 16-bit offsets in v2,
  32-bit offsets in v3, width extrema and zero-width count,
  bounded extents from width and height, sum/maximum declared glyph
  byte lengths, presence of space for the conventional extra sentinel.
  Individual glyph bytes/offsets are not returned; byte totals sum
  declared glyph extents and are not unique-storage counts.
- Vector glyph-table inventory: 16-bit stroke offsets relative to bits
  start, width descriptors for proportional or fixed layouts,
  monotonic extent bounds using the terminal entry, byte-count and
  width aggregates. Stroke commands are never interpreted.
- FONTDIR entry count, ordinal, common header metrics and trailing
  device and face strings. Numeric font resources are compared with
  directory entries by ordinal; duplicate/missing/unmatched and
  inconsistent records generate warnings. Fontdir-relative labels
  are read inline, not via offsets intended for standalone FNT.

## Bounds and limitations

Up to 256 NE resource types, 1024 resource records, resource shift
at most 16, 256 font resources and directory entries, 8 MiB per font
resource, 1 MiB per directory, 1024 bytes per terminated label.
Malformed resource ranges, overlap and font headers may yield partial
descriptors if another valid face remains; no readable font resource
means detection falls through to other parsers. Missing/nonconformant
headers and glyph-table bounds emit warnings rather than become
arbitrary reads. No executable segments or non-font payloads are
processed. Legacy Microsoft v2/v3 resource-only NE layout is supported;
PE-based font resources, code-bearing modules, FNT v1, standalone FNT,
advanced color/ABC glyph-table interpretation and external bitmaps are
not supported. Such color/ABC/external variants retain header-only
metadata with warnings where a font is otherwise recognizable.
No bitmap or vector stroke payload extraction, rendering, installation
or execution. `complete` indicates only the supported checks.

## Independent validation

The existing ISO10646_Kana FON fixture was independently read using
FreeType's WinFNT API: FNT v3, 3748-byte font resource, 8pt, 96dpi,
6×10 pixels, ascent 8, weight 400, character codes 32–255 (224
characters plus FreeType's extra missing glyph). Its bitmap table has
no conventional extra sentinel and is reported with a warning while
all 224 encoded character extents are bounded.

An original two-face NE FON specimen generated from simple bitmap
patterns and independently opened by FreeType contains a v2
variable-width face (Synthetic Two, 8px, three characters, weight 400)
and v3 fixed-width face (Synthetic Three, 6×10px, three characters,
weight 700, charset 238). Both FONTDIR entries and metrics match.
Tests also construct vector/flag descriptors and malformed NE,
resource, FNT and FONTDIR variants without rendering them.

## References

- [Microsoft Windows Developer's Notes Q65122: Executable-File Header Format](https://jeffpar.github.io/kbarchive/kb/065/Q65122/)
- [Microsoft Windows Developer's Notes Q65123: Font-File Format](https://jeffpar.github.io/kbarchive/kb/065/Q65123/)
- [Microsoft FONTDIRENTRY](https://learn.microsoft.com/en-us/windows/win32/menurc/fontdirentry)
- [Microsoft Resource File Formats](https://learn.microsoft.com/en-us/windows/win32/menurc/resource-file-formats)
