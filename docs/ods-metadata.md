# ODS metadata

FormatParser.parse(binary) returns a document with format :ods.
Spreadsheet and spreadsheet-template OpenDocument package MIME types are
recognized exactly, with package manifest checks. Incomplete archives may
retain detection-only format with complete: false.

## Extracted metadata

- Shared ODF manifest, root meta.xml properties and typed custom metadata,
  cached document statistics, styles, page layout, settings, media and
  embedded descriptors, encryption/signature/macros presence as documented
  in [ODT metadata](odt-metadata.md). Embedded subdocument metadata never
  overwrites the root document's properties.
- Ordered workbook sheet names, indices, style identifiers, hidden
  visibility (table:display, including a bounded style parent chain),
  protection flags/key presence (not the key), print range metadata;
  workbook structural protection and scripts-container presence.
- Distinguish **encoded counts** (actual XML row/column/cell/covered
  cell/formula elements) and **logical counts** (weighted by row and
  column repeats). Repeated rows/columns/cells are never expanded. Each
  sheet has represented rows, declared columns, maximum represented row
  width, maximum of the two column counts and represented cells (sum of
  row widths times row repetition, including covered and empty cells).
  Occupied bounds are defined by typed-cell or formula-presence attributes,
  not cell values, rendered geometry or a guessed Excel used range.
- Logical formula/typed/validated cell counts, type and style histograms,
  hidden/collapsed/filtered row and column counts; ordered row/column
  repetition descriptors. Merged and matrix span descriptors represent
  anchor position, span size and row/column repeat without generating
  individual merged cells.
- Workbook and sheet named ranges/expressions (names and address metadata
  only; expression text omitted), validation names/types of allowed
  behavior and base addresses without conditions; database range
  descriptors, filter/sort/source type counts, pivot table target and
  internal source-range/field orientation counts. Connection strings,
  SQL and queries are never retained.
- Drawing/shape/frame/image/chart/object and annotation counts,
  associated chart/embedded directory descriptors from the manifest,
  external hyperlinks and linked-table/drawing resource references as
  inert targets. Selected LibreOffice conditional-format range/rule counts.
  No cell, formula, cached value, chart-series, annotation or embedded
  document content is returned.

## Bounds and limitations

Uses the shared bounded ODF/ZIP/XML reader, see
[ODT metadata](odt-metadata.md): at most 8,192 ZIP entries and an 8 MiB
directory; selected compressed/expanded parts up to 8 MiB, 32 MiB sum
and 2,048 read attempts; XML depth 64 and 250,000 events per part.
No runtime dependencies; no extraction to disk.

At most 512 sheet descriptors, 2,048 span/reference/global name descriptors,
1,024 row/column descriptors, per-sheet named ranges, conditional-format
and global validation/database descriptors, 512 pivot/annotation descriptors,
2,048 histogram keys. Repeat/span attributes are parsed as bounded positive
integers (up to 32-character lexical integer); absent defaults to one,
invalid becomes one, and parsed values above 1 trillion are clipped at
that ceiling. Invalid/clipped explicit repeats emit a warning. Repeats
are handled by integer arithmetic, even if aggregate represented counts
exceed normal spreadsheet or machine-integer dimensions; no memory
allocation proportional to the represented dimensions. Counts are not
a validity or occupancy guarantee. A malformed/unclosed row may leave
partial positional counts.

Metadata collections may truncate; complete means recognized
spreadsheet body and no recorded warnings, not full schema validity,
complete rendering or exhaustive collections. Hidden count covers
observed sheet descriptors; absent explicit/parent visibility defaults
visible, parent traversal is bounded to 16. The shared style/settings
reader retains selected lexical/typed metadata only; duplicate settings
names retain the last observed value. No style/rendering inheritance
beyond the bounded visibility lookup, actual cell content, formula
evaluation, chart rendering or data payloads, pivot computation,
conditional validation, external data access, macros, decryption, full
ODF extensions, external XML entities/DTDs, ZIP64 or signature trust.
Other formats preserve existing behavior.

## References and evidence

- [OASIS ODF 1.3 Part 2: Packages](https://docs.oasis-open.org/office/OpenDocument/v1.3/OpenDocument-v1.3-part2-packages.html).
- [OASIS ODF 1.3 Part 3: Schema](https://docs.oasis-open.org/office/OpenDocument/v1.3/os/part3-schema/OpenDocument-v1.3-os-part3-schema.html).
- [OASIS ODF 1.2](https://docs.oasis-open.org/office/v1.2/os/OpenDocument-v1.2-os.html).

The original synthetic test-generated-metadata.ods was generated
with odfpy 1.4.1 and reopened successfully using odfpy. ElementTree
independently verified ordered sheets, three encoded rows/1,002
represented rows, five columns, named range, validation and annotation.
ZIP CRC and first/stored/no-extra/no-comment mimetype were directly
verified; odflint's Python 3 bytes-vs-string false positive for the
mimetype entry is documented in [ODT metadata](odt-metadata.md), and
no XML grammar errors were reported. No claim of full schema conformance.

Additional in-memory tests exercise trillion-row/column repeats without
expansion, malformed/clipped repeats, merge and formula counts, nested
chart metadata isolation, pivot/database structure, encrypted content,
signature/macros, unsafe links, malformed/oversized XML, legacy
truncation and ODF 1.3/UTF16 metadata. All fixture generation and
validation tools are test-only.
