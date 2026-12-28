# XLSX metadata

FormatParser.parse(binary) returns a document with format :xlsx. The
parser recognizes SpreadsheetML via the root office-document relationship
and declared workbook content type (including templates, macro-enabled
workbooks and add-ins), not a hard-coded workbook path. Strict and
Transitional namespace variants are recognized. An unverified package may
retain detection-only format with complete: false.

## Extracted metadata

- OPC package inventory: content-type counts, declared sizes, media,
  custom XML, embedded-file, macro and signature descriptors. No payloads
  are read. Core, extended and typed scalar custom properties are shared
  with [DOCX](docx-metadata.md).
- Workbook properties: file/version, calculation settings, workbook
  protection flags, view descriptors, ordered sheet names/IDs/visibility
  and types, defined-name descriptors (not their expressions), pivot cache
  IDs and external-reference count.
- Sheet descriptors: internal relationship resolution, sheet root, declared
  dimensions and observed bounds from valid A1 cell coordinates, presence
  counts of explicit rows, cells, formula/value elements, inline strings,
  merged ranges, hyperlinks, validations, conditional formatting, drawing,
  table, pivot and legacy/embedded object references, breaks and controls.
  Counts are markup observations, not populated-cell counts.
- Sheet styles and cell-type histograms, hidden row/column-range counts;
  column metadata, merge ranges, view/frozen pane, page and layout settings,
  filter range, protection flags (no password/hash/salt), validation types
  and ranges, conditional-format ranges, hyperlink reference IDs and
  internal location presence. Lexical OOXML attribute values retained.
- Shared strings: declared count/unique count and observed number of string
  elements, not any string text. Style sheets: declared/observed group
  counts, number format IDs/codes, ordered cell format reference map and
  named styles. Missing parts remain nil.
- Related tables: names/IDs, ranges and column counts; drawings: anchor
  and shape counts plus chart descriptors (chart types, series and axes
  counts); pivot table/cache attributes and field counts; comments count;
  workbook connections/external-link/calc-chain part counts/relationships.
  No connection strings, queries, cell values, cached chart series,
  formulas, name expressions, validation expressions, comments or
  embedded-file content are returned.
- Root, workbook, sheet and selected related-part relationships include
  mode, raw target and internal part presence. The top-level external
  relationship count covers root/workbook/sheets, not the entire nested
  relation graph. No external targets are accessed.

## Bounds and limitations

Uses the shared OPC ZIP/XML infrastructure documented in
[DOCX metadata](docx-metadata.md): ZIP32 directory limits of 8,192 entries
and 8 MiB, selected part limits of 8 MiB compressed and expanded, 32 MiB
aggregate selected part bytes and 2,048 read attempts, bounded XML events
(250,000 per part), depth (64) and attribute sizes. Zero runtime dependencies.
ZIP64, encrypted/multi-disk archives, unsupported compression, malformed
ZIP/XML, traversal and external entity/resource resolution are not decoded.
No files are extracted to disk.

At most 512 sheet descriptors, 1,024 defined-name descriptors, 512 pivot
cache descriptors, 64 workbook/sheet views, 2,048 histogram keys, 2,048
number formats/merge ranges, 4,096 cell formats, 1,024 named styles,
column ranges, validations, conditional-format and hyperlink descriptors,
and 128 related parts per type (with at most 128 chart relationships per
drawing). Other shared OPC limits also apply. Metadata collections can be
truncated even if the package is otherwise valid; a sheet limit, bad root,
missing sheet or failed read emits a warning. Complete means recognized
workbook and selected traversal with no recorded warnings, not schema
validation or exhaustive extraction. Invalid cell references are excluded
from observed bounds; declared dimensions may disagree with them.

No rendering, computation, formula evaluation, macros, decryption, digital
signature validation, external data connections, spreadsheet contents,
full style/theme resolution, conditional-format evaluation, pivot data
rendering, charts beyond descriptors, or arbitrary nested relationship
traversal. Presence/count of chart or pivot parts is not proof of valid
content or functionality. Other document formats are unchanged.

## References and evidence

- [ECMA-376 / ISO/IEC 29500](https://ecma-international.org/publications-and-standards/standards/ecma-376/),
  Part 1 (SpreadsheetML, DrawingML, properties), Part 2 (OPC), Part 3
  (Markup Compatibility), Part 4 (Transitional).

The synthetic test-generated-metadata.xlsx was generated using XlsxWriter
3.3.7 and independently checked with openpyxl 3.1.5: two ordered sheets,
hidden sheet, sheet dimensions, formula presence, table range, frozen panes,
protection, chart and document/custom properties. ZIP CRC also verified by
unzip -t. Both Python tools are fixture-generation/validation only, not
runtime dependencies. Additional tests synthesize malformed and pivot/connection
descriptor variants in memory; these are structural tests rather than claims
of spreadsheet schema validity.
