# TrueType font metadata

`FormatParser.parse(binary)` returns a font with format `:ttf` for
a standalone TrueType SFNT (0x00010000). Legacy Apple true signatures
are accepted when accompanied by a plausible SFNT directory. The
[OpenType CFF parser](otf-metadata.md) reuses the SFNT metadata readers. The
[WOFF1 parser](woff-metadata.md) also reuses them; WOFF2/FON classifiers remain separate. This
change does not introduce TrueType Collection (ttcf) parsing.

## Extracted metadata

- SFNT header and directory: version signature, declared table count,
  search parameters, table tags, offsets/lengths/alignment, duplicate/
  overlapping/invalid descriptors, stored table checksums and verification
  status. The head table's checksum adjustment is zeroed for its table
  checksum; bounded whole-file checksum is independently verified.
  Inert table names/sizes can identify extensions without decoding their
  payloads.
- Name-table formats 0 and 1: bounded localized platform/encoding/
  language and name-ID records, language tags, stable best name per
  ID (English preference), conventional IDs including family/subfamily,
  full/unique/PostScript and typographic/WWS names, version, designer/
  manufacturer, copyright/trademark, licensing and URLs. Axis/instance/
  palette names resolve via name IDs. Unicode and Windows Unicode/
  symbol names (UTF-16BE), Mac Roman, ISO ASCII/Latin-1 are supported;
  unknown encodings are descriptors with a nil value and no raw text.
- head: revision, units per em, creation/modification Mac epoch timestamps,
  bounding box, flags, style, minimum recommended PPEM, loca format.
  maxp: glyph count and declared TrueType instruction/point/contour/
  component resource maxima. hhea/vhea: ascent/descent/line gap, maximum
  advance, side bearing and extent metrics, caret and long-metric
  counts. OS/2 version-specific weight/width, average advance, embedding
  restrictions, PANOSE, vendor/family, subscript/superscript/strikeout,
  selection flags, Unicode/codepage masks, first/last character,
  typographic/Windows metrics, x/cap height and optical sizes. post:
  italic angle, pitch, underline, memory values and declared glyph-name
  count. PCLT printer-font header metadata where present.
- Validated loca offset count/monotonicity/glyf bounds, empty record
  count, total encoded glyph bytes and maximum record length; hmtx/vmtx
  aggregate minimum/maximum advance and side bearing and metric counts.
  The reported head/hhea values are declared metadata, not necessarily
  recomputed from actual glyphs. No per-glyph outline or instruction data.
- cmap encoding records and unique subtable descriptors: formats 0, 4,
  6, 10, 12 and 13 nonzero valid glyph index mapping coverage as inclusive
  integer ranges, counts, and Unicode union with surrogate exclusion.
  Direct segment/group coverage uses range arithmetic; only encoded glyph
  index arrays are scanned. Format 14 variation-selector counts and
  default/nondefault mapping counts, without returning glyph mappings.
  Legacy formats 2 and 8 retain descriptors but have no computed coverage.
  Nonconformant legacy format-4 terminal U+FFFF sentinel with delta 1
  and range offset 0xFFFF is treated as unmapped with an explicit warning.
- GSUB/GPOS scripts, language systems/defaults, feature tags and counts,
  lookup type/flags/subtable counts/mark filtering indicator and feature
  variations presence; no operations performed. GDEF version, offsets
  and class record counts; legacy kern OpenType v0/Apple v1 subtable
  flags/format and format-0 pair counts, not pairs/adjustment values.
- fvar variation axes, fixed-point min/default/max, flags/name,
  named-instance coordinates/name/PostScript name. STAT design axes,
  ordering and axis-value formats 1–4, elided fallback/name references.
  avar normalized mapping points and v2 variation-store offsets, gvar
  axis/glyph/shared tuple counts, HVAR/VVAR/MVAR/cvar presence; no
  interpolation or variation-store/outline deltas applied.
- COLR v0 base/layer counts and v1 base paint/layer list counts/offsets,
  bounded CPAL palette indices and RGBA colors (v1 labels/types);
  EBLC/CBLC strike metadata, sbix PPEM/PPI strike descriptors,
  SVG glyph-range and embedded document extent descriptors only.
  No image, SVG XML or paint data extracted/executed.
- gasp grid-fit/smoothing PPEM ranges, hdmx/LTSH/VDMX header counts,
  fpgm/prep/cvt and other outline/variation/bitmap table presence and
  size, DSIG signature count/flags. No hint program execution or
  signature verification.

## Safety and limits

Up to 1,024 tables, validated non-overlapping table ranges; each selected
table at most 8 MiB, checksums up to 8 MiB per table and 16 MiB total
plus a separate 16 MiB whole-file check. No raw image/glyph/script bytes
returned. Unreadable/oversized tables retain only directory descriptors
and warnings. Misaligned, duplicate tags, invalid ranges, overlap and
corrupt checksums are reported. No checksum is claimed for a skipped table.

Up to 2,048 name records, 256 language tags, 16 KiB per name and 256 KiB
total input name-byte budget. Up to 128 cmap encoding records, 8 MiB
cumulative unique subtable reads, 8,192 segments/groups per subtable,
262,144 encoded array entries, 8,192 retained ranges per subtable and
32,768 across subtables, 8,192 final union ranges. Direct cmap ranges
are never expanded into Unicode codepoint arrays. Per-subtable mapped
count is computed before retention clipping; union count may be a lower
bound when coverage_complete is false or ranges are clipped. 256
variation selectors and 8,192 encoded mapping records per selector.
Up to 128 scripts, 32 languages per script plus default, 1,024
feature/lookup/legacy kern descriptors; no actual lookup contents.
64 axes, 256 named instances, 512 STAT values, 128 avar mapping points
per axis, 256 palettes and 4,096 color records, 1,024 extra-table
descriptors/strikes. Glyph offset and metric arrays are bounded by the
16-bit glyph count and verified table lengths.

Complete means no recorded parsing warnings, not conformance to the
entire OpenType specification or exhaustive glyph/character support.
No glyph rendering, outlines or raster/image data, glyph substitution,
kerning values, variation interpolation, font program or SVG execution,
external retrieval, full layout validation or signature trust. No runtime
dependencies.

## References and evidence

- [Microsoft OpenType specification: font file](https://learn.microsoft.com/en-us/typography/opentype/spec/otff).
- [OpenType name](https://learn.microsoft.com/en-us/typography/opentype/spec/name),
  [head](https://learn.microsoft.com/en-us/typography/opentype/spec/head),
  [maxp](https://learn.microsoft.com/en-us/typography/opentype/spec/maxp),
  [OS/2](https://learn.microsoft.com/en-us/typography/opentype/spec/os2),
  [cmap](https://learn.microsoft.com/en-us/typography/opentype/spec/cmap),
  [layout common formats](https://learn.microsoft.com/en-us/typography/opentype/spec/chapter2),
  [fvar](https://learn.microsoft.com/en-us/typography/opentype/spec/fvar),
  [STAT](https://learn.microsoft.com/en-us/typography/opentype/spec/stat),
  and [OpenType table specifications](https://learn.microsoft.com/en-us/typography/opentype/spec/).
- Existing Sixty fixture: fontTools 4.60.2 independently confirmed
  227 glyphs, 1,000 units/em, weight 700, 229 Unicode codepoints,
  global bounding box and hmtx/loca aggregates. Parser recovered exact
  coverage and reports the old font's nonconformant header search
  parameters and cmap sentinel. Checksum verification matched.
- Original synthetic `priv/test-generated-metadata.ttf` produced by
  fontTools FontBuilder with original geometric glyphs, five mapped
  Unicode codepoints (including supplementary-plane), two variable
  axes and named instances, localized names, GSUB/GPOS/GDEF, STAT,
  avar, format-14 variation selector, two color palettes, SVG document
  and a one-pixel bitmap strike. FontTools independently reopened it
  with checksum checks and matched counts, axes, names, layout, colors,
  strikes and metric aggregates. No external fonts copied.
- Tests exercise arithmetic format-13 full-domain coverage (without
  expansion), format 0/4/6/10/12/14, localized name format 1,
  COLR v1/CBLC/DSIG descriptors, malformed directory/ranges/offsets,
  coverage and retention limits, checksum errors and seeded mutations.
