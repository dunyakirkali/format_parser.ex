# RTF metadata

`FormatParser.parse(binary)` returns a document with format `:rtf`
for RTF version 1 (the version marker also used by RTF 1.9.1).
Metadata is read by a bounded lexical traversal; RTF is not rendered.

## Extracted metadata

- RTF version, explicit character set/codepage, default font and language
  controls; document information group (title, subject, author, manager,
  company, operator, category, keywords, comment/document comment,
  hyperlink base), generator, cached statistics (version, editing
  minutes, pages, words, characters with/without spaces, internal ID).
  Recorded statistics are not independently recalculated.
- Creation/revision/print/backup timestamp fields and a validated local
  naive date-time where possible; no timezone inference.
- Custom user properties, including integer, floating point, boolean,
  text, and recognizable ISO date/date-time values from explicit static
  property values. Other types and invalid values return nil; a
  bookmark-linked value is identified without resolving its target.
- Declared document/page layout controls (paper size, margins, gutter,
  facing/landscape, tab width, view and protection flags), normalized
  explicit document geometry in twips and points, section delimiters and
  ordered explicit section overrides (dimensions, margins, columns,
  break type, header/footer distance, page numbering and vertical
  alignment); no pagination or default layout calculation.
- Font names/IDs/family/charset/pitch/codepage, style names/IDs/family
  and selected based-on/next/linked-style attributes; color table
  RGB descriptors in order (empty map for auto/unspecified), list/
  list-level/list-override counts, revision-author terminator count
  without names. Counts reflect explicit table records, not rendered
  fonts/styles, and implicit styles with no ID may not be retained.
- Body structural control occurrences (paragraphs, line/page breaks,
  rows, cells, nested table delimiters, section breaks, revision
  controls, fields, footnotes, annotations, header/footer variants,
  bookmarks, shapes and lists). Header/footer/note/annotation/field/
  object payloads are not traversed for body counts.
- Picture/object group descriptors: declared format, source and goal
  dimensions, crop/scale, bitmap characteristics and embed/link/update
  flags; picture wrapper counts. No picture bytes, OLE object payload,
  class/name, field instruction, target URLs or actual embedded file
  extraction. Binary control run byte count includes skipped data in
  unknown destinations.
- Declared read-only/protection/revision flags and password/password-hash
  presence. No password, hash, encryption key or protected content.

Metadata strings implement RTF escaped braces and backslash, hex bytes,
Unicode signed UTF-16 code units/surrogate pairs, scoped fallback-byte
count and selected character symbols. Byte decoding supports Windows
1250–1258, OEM 437/850, Mac Roman, ISO-8859-1 and UTF-8. Font-table
charset and explicit codepage affect metadata names. Other codepages
preserve ASCII and replace unsupported high bytes; a warning indicates
unsupported codepage in retained metadata. Malformed Unicode becomes
replacement characters. Alternate Unicode destinations (upr/ud) retain
the ANSI fallback rather than merging both. Formatting and RTF
destination rules are not a full text renderer.

## Safety and limits

Lexical limits: 32 MiB input prefix, 1,000,000 tokens, group depth 128,
64 letters per control word, 10 decimal digits per parameter (no
unbounded integer parsing), metadata string budget 16 KiB per capture/
256 KiB cumulatively and 1,024 retained descriptors per collection.
Color/revision-author terminator scans stop at 8,192 records. Unknown
starred destinations and known unsupported destinations are skipped by
scope; unknown ordinary control words are ignored per RTF conventions.
Binary controls are skipped by declared byte length with no brace
interpretation; invalid lengths, bad hex, truncated groups, excessive
nesting, token/size limits and unexpected trailing content report
warnings. Root must begin with a version-1 RTF marker. Complete means
the recognized root closed without recorded parsing warnings, not
syntax conformance, validity of opaque data or exhaustive coverage.

No body text extraction, rendering, text/layout reflow, computed page
count, Unicode alternate-destination selection, arbitrary multibyte
legacy codepage conversion, field instruction parsing/evaluation,
hyperlink resolution, execution, object data, image decoding, math
evaluation, macros, decryption, embedded file retrieval, or network
requests. The source bytes for selected metadata are copied into bounded
buffers; other text is not retained. No runtime dependencies.

## References and evidence

- [Microsoft Rich Text Format 1.9.1 (March 2008)](https://officeprotocoldoc.z19.web.core.windows.net/files/Archive_References/%5BMSFT-RTF%5D.pdf):
  header, Unicode RTF, information and user-property groups, document
  and section properties, pictures/objects, and lexical reader.
- Existing `priv/test.rtf`: Word document with title/author/operator,
  generator, 29 font records, 17 color entries, list and row/cell
  structure and a footnote.
- Original synthetic `priv/test-generated-metadata.rtf` created
  independently with macOS `textutil -convert rtf` from two original
  plain-text lines and title, author, subject and keywords. The same
  tool's `-info` independently confirmed title, author, subject,
  keywords and RTF type; `-convert txt -stdout` reopened both original
  lines, including accented text. The parser returned these metadata
  properties without retaining the body.
- Additional constructed tests exercise Unicode, typed property groups,
  geometry, colors, style/list tables, inert destinations, object and
  binary descriptors, malformed prefixes and traversal/retention limits.
