# DOCX metadata

FormatParser.parse(binary) returns a document with format :docx.
The parser recognizes ZIP32 Open Packaging Conventions (OPC) packages by the
root office-document relationship and declared WordprocessingML main part MIME
type, including relocated main parts, Transitional/Strict namespaces, templates
and macro-enabled Word content types. Existing detection for incomplete or
unverified packages with Word-like entries is retained with complete: false;
these are not claimed to be validated documents.

## Coverage

- **Package**: main part, declared type, conformance namespace, entry count,
  declared compressed/uncompressed bytes, MIME type counts and bounded
  media/embedded/custom XML/macro/signature part descriptors. These are
  directory declarations, not verification of the embedded files.
- **Core properties**: title, subject, creator, description, identifier,
  language, keywords, last editor, revision, category, content status, version,
  creation, modification and last-printed dates. ISO-8601 dates retain raw
  text and expose UTC and original offset when parseable.
- **Extended properties**: authoring application/version, company, manager,
  template, editing time, cached page/word/character/line/paragraph statistics,
  document security, presentation-related fields and flags. Page count
  comes from the cached extended property, not pagination; Word may leave
  these values stale or absent.
- **Custom properties**: name, format/property IDs, linked target, typed
  strings, integers, floats, booleans, date/filetime values and selected
  scalar types. Unsupported complex values retain the declared type, with
  a nil value.
- **WordprocessingML structure**: counts of paragraphs, runs, tables, rows,
  cells, drawings/legacy pictures, hyperlinks, bookmarks, embedded objects,
  tracked-change elements, fields (presence, not instructions), content
  controls, page-break markers, alternate chunks, footnote/endnote and
  comment references. Style, numbering and language usage histograms;
  style/numbering definition counts and font names from linked parts.
- **Sections**: page size, margins, columns, grid, section type, page-number
  settings, orientation and other selected section attributes as their
  original lexical OOXML values (e.g. Transitional twips, Strict units);
  header/footer relationship IDs. Counts of paragraphs, tables and drawings
  in related header, footer, footnote, endnote and comment stories, without
  their text.
- **Settings**: selected review and protection, layout, font and display
  settings. Protection hashes and salts are not returned.
- **Relationships**: package root and main-part relationships, raw targets,
  target mode, resolved internal part and presence. External targets are
  inert strings. Relative and absolute package-path targets are normalized
  without crossing the archive root.

## Safety and limits

No runtime dependencies; ZIP inflation uses the Erlang standard library.
The reader never extracts to disk, resolves external XML entities or DTDs,
runs macros, opens linked resources, downloads content, renders the document,
returns body text, field instructions, annotation text or embedded payloads.

ZIP directory validation limits the archive to 8,192 entries and an 8 MiB
directory; entries use valid UTF-8 paths, case-insensitive duplicate detection,
no absolute paths, backslashes, traversal or drives. Selected local headers,
method, flags, lengths, name and CRC are checked against directory data;
stored/deflated entries and data descriptors are supported. Encrypted entries,
ZIP64, multidisk archives and unsupported compression are not decoded. Selected
parts are capped at 8 MiB compressed and inflated and a 32 MiB total budget and 2,048 selected read attempts.
No sibling/nested archive is recursively opened.

The namespace-aware XML scanner limits each part to 250,000 events and 64
nested elements, with bounded attributes and built-in/numeric entities only.
UTF-8 and BOM-declared UTF-16 are supported. Property strings are limited to
16 KiB, custom properties and section list to 512, relationships/content types
to 4,096, per-inventory category to 512, histograms to 2,048 distinct keys
and related stories to 128 per type. Larger collections may be truncated.
Percent-encoded or query-bearing internal targets, nonstandard URI schemes,
unknown extensions and invalid paths are not resolved. A malformed, missing
or oversized selected part may leave partial metadata; complete means the
main XML root was recognized and selected parsing produced no warnings, not
that every part was decoded, schema-validated or every collection exhaustive.

No page rendering, actual word count, digital signature validation, password
decryption, full DrawingML/VML interpretation, full typed vectors/arrays,
custom XML payloads, embedded objects, glossary, markup-compatibility branch
selection, nested relationships or detailed style resolution are implemented.
Raw element counts can include compatibility/fallback elements and nested
tables; they are not rendered counts. Other ZIP-based document formats retain
existing detection only.

## References and fixtures

- [ECMA-376 / ISO/IEC 29500](https://ecma-international.org/publications-and-standards/standards/ecma-376/):
  Part 1 (markup and document properties), Part 2 (Open Packaging Conventions),
  Part 3 (markup compatibility), Part 4 (Transitional migration).
- Existing priv/test.docx: 12 members, including DEFLATE data descriptor entries.
- priv/test-generated-metadata.docx: an original synthetic package generated
  with Python's ZIP library and checked independently with Python ElementTree,
  ZIP CRC validation, and unzip -t. Main/property parts are deliberately
  relocated, with two paragraphs, a table, a header, typed properties, and
  inert link/attachment descriptors. No external URL is accessed.
